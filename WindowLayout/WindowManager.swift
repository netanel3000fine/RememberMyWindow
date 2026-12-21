//this file is in charge of the window manager plus the live records of the windows 
import AppKit
import Carbon
import Combine
import Foundation
import CoreLocation
import ServiceManagement
import UserNotifications

/// Private HIServices call: the CGWindowID behind an accessibility window.
/// See `WindowManager.windowNumber(of:)`.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// The `AXValue` an accessibility query returned, or nil if it returned
/// something else.
///
/// `AXValue` is a CoreFoundation type, and a Swift cast does not check CF types
/// the way it checks class types: `as!` reinterprets whatever it was handed and
/// passes it to `AXValueGetValue`, which then reads it as a `CGPoint` or
/// `CGSize`. An app that answers a position query with a different CF type
/// takes the whole process down. `CFGetTypeID` is the only real test.
///
/// `axFrame(of:)` already guards this way. This is that guard, in one place, so
/// the rest of the file can use it too.
private func axValue(_ ref: CFTypeRef?) -> AXValue? {
    guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    return (ref as! AXValue)
}

struct DisplayConnectionRestoreContext: Sendable {
    let title: String
    let showHelloPill: Bool
}

private struct DisplayRestoreToken: Sendable, Equatable {
    let screenKey: String
    let generation: Int
}

private struct DisplayConnectionRestoreRequest {
    let title: String
    let sendsSystemNotification: Bool
    let token: DisplayRestoreToken
}

private struct PendingDisplayRestore {
    let token: DisplayRestoreToken
    let title: String?
}

private enum AutoLayoutWindowKey: Hashable {
    case cgWindow(bundleID: String, windowID: CGWindowID)
    case window(WindowID)
}

private struct TrackedAutoLayoutWindow {
    let openingOrder: UInt64
    var processID: pid_t?
    var record: WindowRecord
}

private struct PendingWindowDestruction {
    let processID: pid_t?
    let bundleID: String?
    let cgWindowID: CGWindowID?
    let title: String?
    let occurredAt: Date
}

@MainActor
final class WindowManager: NSObject, ObservableObject, CLLocationManagerDelegate, UNUserNotificationCenterDelegate {

    static let shared = WindowManager()

    // MARK: - Published state
    @Published var store: LayoutStore = LayoutStore() {
        didSet { persist() }
    }
    @Published private(set) var currentFingerprint: ScreenFingerprint = .current()
    @Published private(set) var isTracking: Bool = false
    /// True until the first complete WindowServer-backed window capture finishes.
    /// The onboarding UI uses this to show a transient, app-owned loading state.
    @Published private(set) var isWindowServerInitializing: Bool = true
    @Published private(set) var recentEvents: [TrackingEvent] = []
    

    @Published var statusMessage: String = "Ready"
    @Published var selectedSnapshotKey: String? = nil
    /// The app selected in the main window from the most recently opened menu bar list.
    @Published var selectedAppBundleID: String? = nil
    /// The specific auto save capture entry currently selected for preview. Nil means the latest entry.
    @Published var selectedAutoSaveEntryID: UUID? = nil
    /// The specific window record currently selected for preview highlighting.
    @Published var selectedRecordID: UUID? = nil
    /// Live-updating window list (never persisted). Updated only after a window event,
    /// or by the legacy poller when it detects a change.
    @Published private(set) var liveRecords: [WindowRecord] = []
    @Published var hasAccessibilityPermission: Bool = AXIsProcessTrusted()
    @Published var launchAtLogin: Bool = false {
        didSet {
            if launchAtLogin != (ServiceManagement.SMAppService.mainApp.status == .enabled) {
                updateLaunchAtLogin(enabled: launchAtLogin)
            }
        }
    }

    // Sentinel key used to identify the live layout selection (not stored in the snapshot dict).
    static let liveKey = "__live__"

    // MARK: - Private
    private var permissionCheckTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var windowObservers: [AnyObject] = []
    private var debounceTask: Task<Void, Never>?
    private let saveURL: URL

    // Throttle: only record a window move/resize after it's been still for 0.8 s
    private var pendingSaves: [WindowID: WindowRecord] = [:]

    // ── Settle gate ────────────────────────────────────────────────────────
    // A capture taken while a window is in flight records a state nobody asked
    // for. The accessibility frame and the CG frame disagree during a move, the
    // window matches neither, and it is dropped from the layout entirely.
    //
    // Rather than reconstruct the pairing afterwards, wait: geometry that is
    // still changing is not an arrangement yet. Two consecutive identical
    // samples mean the desk has stopped moving.
    private var lastGeometrySignature: [CGWindowID: CGRect] = [:]
    private var settleWaitStartedAt: Date?
    private var settleRecheckTask: Task<Void, Never>?
    private var coordinatedShrinkDetector = CoordinatedShrinkDetector()
    private var coordinatedShrinkDetectionNeedsRebase = true

    /// Gap between geometry samples. Long enough that a drag or macOS window
    /// animation (e.g. Exposé, Stage Manager, Space return) completely finishes settling.
    private static let settleSampleInterval: UInt64 = 400_000_000

    /// How long to keep waiting for the desk to stop moving.
    ///
    /// A time budget rather than a count of samples: what matters is how long
    /// auto-save may stay silent, and tying that to a sample count means
    /// changing the sample interval silently changes the guarantee. Ten seconds
    /// outlasts any hand-driven drag, while still bounding the damage if some
    /// app animates its window geometry for ever — that case degrades to one
    /// capture every ten seconds rather than none at all.
    private static let settleMaxWait: TimeInterval = 10
    private var flushTask: Task<Void, Never>?
    private var trackingTask: Task<Void, Never>?
    private var lastKnownWindows: [WindowID: (frame: CGRect, id: UUID)] = [:]
    /// Runtime-only open order and latest stable frame for Auto Layout windows.
    /// CG window IDs keep the order stable even when titles or AX indices change.
    private var trackedAutoLayoutWindows: [AutoLayoutWindowKey: TrackedAutoLayoutWindow] = [:]
    private var nextAutoLayoutWindowOpeningOrder: UInt64 = 0
    private var didInitializeAutoLayoutWindowOrder = false
    private var pendingAutoLayoutOpeningOrders: [AutoLayoutWindowKey: UInt64] = [:]
    private var pendingWindowDestructions: [PendingWindowDestruction] = []
    private var windowDestructionResolutionTask: Task<Void, Never>?
    /// AX observers for event-driven window tracking. Keyed by PID.
    /// Each entry holds the AXObserver and its run-loop source so we can tear it down cleanly.
    private var axObservers: [pid_t: (observer: AXObserver, source: CFRunLoopSource)] = [:]
    private var axEventDebounceTask: Task<Void, Never>?
    /// Coalesces noisy AX notifications. Some apps emit move/resize notifications continuously
    /// even when their window is not changing, so never turn every notification into a full scan.
    private var isAXFlushScheduled = false
    private var lastAXCaptureDate: Date?
    private var axIdleCaptureInterval: TimeInterval = 2
    /// Persists AX window info across captures. When an app loses AX visibility (not frontmost,
    /// or in its own full-screen Space), AX returns virtual-space coordinates that are useless.
    /// We cache the last-known accurate frames and reuse them in those cases.
    private var cachedAXWindowsByPID: [Int32: [AXWindowInfo]] = [:]
    private var lastCGWindowsByPID: [Int32: [CGWindowBriefInfo]] = [:]
    private let locationManager = CLLocationManager()
    @Published private(set) var currentLocation: CLLocation? = nil
    @Published var locationAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    private var pendingSaveName: String? = nil
    private var pendingSaveUpdate = false
    private var pendingCapturedWindows: [WindowRecord]? = nil
    private var pendingFP: ScreenFingerprint? = nil
    /// Set when the store existed at launch but could not be read. While true,
    /// saving is refused: the file on disk is a library the user still wants,
    /// and the empty one in memory is not.
    private var storeIsUnreadable = false

    /// Durable home for the live layout, in its own file. Built once the
    /// support directory is known, which is why it is not a `let`.
    private(set) var autoSaveStore: AutoSaveStore?
    private var isWaitingForLocationPermission: Bool = false
    private var didPerformLaunchRestore: Bool = false
    private var isLiveLayoutServerReady: Bool = false
    private var initialWindowServerCaptureInFlight: Bool = false
    /// Backstop for the two points where a save parks waiting on CoreLocation.
    /// Without it a callback that never arrives loses the save outright: the
    /// pending state stays set, the status line reads "Waiting for location
    /// permission…" forever, and pressing Save again does not help, because the
    /// authorization status never changes. Dismissing the system prompt without
    /// choosing does exactly that.
    private var locationWaitTimer: Timer?
    /// Set when a backstop has fired, so the save it resumes does not park again.
    private var locationWaitGaveUp = false
    /// How long a save waits on the system permission prompt before giving up.
    private static let locationPermissionWaitLimit: TimeInterval = 30
    /// How long a save waits on a fresh fix before giving up.
    private static let locationFixWaitLimit: TimeInterval = 15
    private var isWaitingForLocationUpdate: Bool = false
    private var lastLocationTimestamp: Date? = nil
    // MARK: - Screen Lock Tracking
    private var _isScreenLockedState: Bool = false
    private var isHandlingScreenUnlock: Bool = false
    private var screenUnlockCooldownTask: Task<Void, Never>? = nil

    /// Returns true if the macOS user session or screen is currently locked.
    var isScreenLocked: Bool {
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
            if (dict["CGSSessionScreenIsLocked"] as? Bool) == true ||
               (dict["CGSSessionScreenIsLocked"] as? Int) == 1 ||
               (dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true {
                return true
            }
        }
        return _isScreenLockedState
    }

    struct PendingUnlockRestoreAction {
        let snapshot: LayoutSnapshot
        let restoredCount: Int
        let totalCount: Int
        let connectedDisplayNames: [String]
        let displayConnection: DisplayConnectionRestoreContext?
        let shouldSendShortcut: Bool
    }
    private var pendingUnlockAction: PendingUnlockRestoreAction?
    /// Set when a display change lands while the screen is locked. The restore
    /// is held until unlock instead of running behind the lock, because window
    /// positions set there do not stick: measured, every set-position returned
    /// -25205, and seven windows never moved through eighteen correction passes
    /// and three nudges, while the same layout restored by hand once unlocked
    /// placed all seven in about four seconds, with no error. Across eight
    /// restores, the unlocked ones logged no AX errors and the locked or
    /// lock-spanning ones logged seven and eleven. See `restoreHeldForUnlock()`.
    private var pendingDisplayRestore: PendingDisplayRestore?

    /// What a restore held back for one app because it was not displayed.
    struct HeldUntilShown {
        /// The minimised windows this restore held. One that is no longer
        /// minimised has been brought back.
        ///
        /// The windows themselves, not a count of them. A count taken over
        /// the held windows and compared against every minimised window in
        /// the app never falls when an extra minimised window, one with no
        /// saved record, stays down: two minimised, one held, and restoring
        /// the held one leaves `1 < 1`.
        let minimisedWindows: [AXUIElement]
        let appWasHidden: Bool
    }
    /// Windows the last restore held because they were minimised or their
    /// app was hidden, restored when they are shown. See `restoreShownHeldApps`.
    private var heldUntilShown: (snapshot: LayoutSnapshot, apps: [String: HeldUntilShown])?

    /// Whether accessibility reports this window as minimised.
    static func isMinimised(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    /// Restores each held app that now shows a window it did not before: the
    /// app is no longer hidden, or it has fewer minimised windows than when
    /// the restore held them. Silent, like the Space-held restore, because it
    /// finishes a restore the user has already been told about.
    private func restoreShownHeldApps(reason: String) {
        guard let held = heldUntilShown, !held.apps.isEmpty else { return }
        guard held.snapshot.screenKey == currentFingerprint.key else {
            log("Dropping windows held until shown — the display setup changed", level: .moderate, type: .restore)
            heldUntilShown = nil
            return
        }
        guard !isScreenLocked else { return }
        let running = NSWorkspace.shared.runningApplications
        var shown: [String] = []
        for (bundleID, entry) in held.apps {
            guard let app = running.first(where: { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID }) else { continue }
            if entry.appWasHidden {
                if !app.isHidden { shown.append(bundleID) }
                continue
            }
            // A held window that has closed also reads as not minimised. The
            // restore that follows finds nothing for it and holds whatever
            // is still down, so that costs one pass and nothing else.
            if entry.minimisedWindows.contains(where: { !WindowManager.isMinimised($0) }) {
                shown.append(bundleID)
            }
        }
        guard !shown.isEmpty else {
            log("\(reason) — \(held.apps.count) app(s) still held, none shown yet", level: .verbose, type: .restore)
            return
        }
        log("\(reason) — restoring \(shown.count) app(s) with windows held until shown", level: .moderate, type: .restore)
        var remaining = held
        for bundleID in shown { remaining.apps.removeValue(forKey: bundleID) }
        heldUntilShown = remaining.apps.isEmpty ? nil : remaining
        for bundleID in shown {
            restore(snapshot: held.snapshot,
                    animated: store.restoreAnimated,
                    specificAppBundleID: bundleID,
                    showNotification: false,
                    skipCommandSend: true)
        }
    }

    /// Windows a restore could not reach because they are parked on a Space the
    /// user is not on, held until they go there. See `retryDeferredRestore`.
    private var deferredRestore: (snapshot: LayoutSnapshot, bundleIDs: Set<String>)?
    /// How many windows are still waiting for their Space, for the UI to say so.
    var deferredRestoreCount: Int {
        guard let d = deferredRestore else { return 0 }
        return d.snapshot.records.filter { d.bundleIDs.contains($0.windowID.appBundleID) }.count
    }

    /// Tracks recent full restore completions and their restored application bundle IDs
    /// to guard against spurious single-app auto-restores immediately following full restore.
    private var lastFullRestoreTime: Date = .distantPast
    private var lastFullRestoreBundleIDs: Set<String> = []

    /// Bundle IDs of every app that was already running when RememberMyWindows launched,
    /// or when a display configuration was connected.
    /// Used by the capture classifier to suppress false green [+] badges for apps that
    /// were never launched by the user during this session.
    var startupBundleIDs: Set<String> = {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }()

    override private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("RememberMyWindows", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        saveURL = dir.appendingPathComponent("layouts.json")
        super.init()

        autoSaveStore = AutoSaveStore(directory: dir) { [weak self] message, isDebug in
            // A refusal means auto-save is deliberately not recording, which the
            // user has no other way to discover. Routine writes stay verbose;
            // anything that declines to save is reportable at the default level.
            let level: LogLevel = message.contains("rejected") || message.contains("refusing")
                ? .moderate : .verbose
            self?.log(message, level: level, type: isDebug ? .debug : .autoSave)
        }

        // Re-capture the settled window positions right before committing a blue (moved) row so
        // that the thumbnail always reflects where windows ended up, not where they were at first
        // detection. By commit time the 3-second settle has elapsed and the AX tree is stable.
        autoSaveStore?.isRestoreActive = { [weak self] in
            self?.isAnyRestoreEngineActive ?? false
        }
        autoSaveStore?.shouldSuppressBlueMoveCapture = { [weak self] in
            guard let self else { return false }
            return self.pendingAppLaunchRestores > 0 || Date() < self.appLaunchRestoreBlueSuppressionUntil
        }
        autoSaveStore?.onWillCommitMovement = { [weak self] screenKey in
            guard let self else { return .useOriginal }
            if self.isAnyRestoreEngineActive {
                self.hasPendingMovementWaitingForDesktop = false
                self.pendingMovementScreenKey = nil
                return .discard
            }
            // Scan only if the focused space is desktop, as usual; otherwise wait in the queue
            guard !self.isFocusedOnNonDesktopSpace && WindowSpaces.isCurrentSpaceDesktop() else {
                self.hasPendingMovementWaitingForDesktop = true
                self.pendingMovementScreenKey = screenKey
                self.log("Window movement settle occurred while on non-desktop space — queued until return to desktop", level: .moderate, type: .autoSave)
                return .waitInQueue
            }
            let fp = self.currentFingerprint
            guard fp.key == screenKey else { return .discard }
            let fresh = self.captureAllWindows(for: fp, silent: true)
            guard !self.isAnyRestoreEngineActive else { return .discard }
            guard !fresh.isEmpty else { return .useOriginal }
            let held = self.holdingHeldWindows(fresh, screenKey: screenKey)
            let sharpened = self.sharpenMovementRecordsAgainstCache(held, screenKey: screenKey)
            return .refreshed(sharpened)
        }

        // Forward autoSaveStore mutations to WindowManager so SwiftUI views (capture lists, hero cards,
        // and debug viewers) re-render immediately when captures are recorded or display events occur.
        autoSaveStore?.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        // Forced flush points. The coalescing interval is deliberately long, so
        // without these the last state before a shutdown is the one lost.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(flushAutoSave),
            name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(flushAutoSave),
            name: NSWorkspace.willPowerOffNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(flushAutoSave),
            name: NSApplication.willTerminateNotification, object: nil)
        
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationAuthorizationStatus = locationManager.authorizationStatus
        
        launchAtLogin = ServiceManagement.SMAppService.mainApp.status == .enabled
        UNUserNotificationCenter.current().delegate = self
        
        load()
        if !store.autoSaveEnabled {
            selectedSnapshotKey = Self.liveKey
        }
        startPermissionMonitoring()
    }

    // MARK: - Safe AX Element Creation

    /// Creates an AXUIElement for an application PID with a safe messaging timeout (150ms default)
    /// to ensure unresponsive external apps never freeze the main thread or background scans.
    /// Launch an application, giving up after `timeout` seconds.
    ///
    /// Replaces a `DispatchSemaphore.wait(timeout:)` around the callback form,
    /// which blocks a thread and is an error in the Swift 6 language mode. The
    /// bound is preserved: whichever finishes first decides, and a launch that
    /// never returns reports failure rather than stalling the restore.
    nonisolated static func launch(_ url: URL,
                                   configuration: NSWorkspace.OpenConfiguration,
                                   timeout: TimeInterval = 4.0) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Find an installed application by its name.
    ///
    /// `launchApplication(_:)` took a name and was deprecated in macOS 11 in
    /// favour of `openApplication(at:configuration:)`, which takes a URL — so a
    /// name has to be resolved to one. Searches the same standard locations the
    /// old call did, and returns nil rather than guessing.
    nonisolated static func applicationURL(named name: String) -> URL? {
        let bare = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        var directories = [URL(fileURLWithPath: "/Applications"),
                           URL(fileURLWithPath: "/System/Applications"),
                           URL(fileURLWithPath: "/Applications/Utilities"),
                           URL(fileURLWithPath: "/System/Applications/Utilities")]
        if let home = FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask).first {
            directories.insert(home, at: 0)
        }
        for directory in directories {
            let candidate = directory.appendingPathComponent("\(bare).app")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// `nonisolated`: it reads no actor state, it just wraps two C calls on a
    /// pid, and the background restore path needs it off the main actor.
    nonisolated static func createAXElement(for pid: pid_t, timeoutSeconds: Float = 0.15) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, timeoutSeconds)
        return element
    }

    /// The CGWindowID of an accessibility window, the same number a record
    /// captures from `kCGWindowNumber`, or nil when it cannot be read.
    ///
    /// Accessibility has no public attribute for it. `_AXUIElementGetWindow` is
    /// private, and window managers such as Rectangle, AltTab and Hammerspoon
    /// rely on it. A failure only means Pass 0 finds no match and the older
    /// passes decide, exactly as before.
    nonisolated static func windowNumber(of element: AXUIElement) -> CGWindowID? {
        var number: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &number) == .success, number != 0 else { return nil }
        return number
    }

    /// Whether this process is parked on another Space: none of its windows is
    /// on screen where the user is, and at least one is on a Space that is not
    /// in front. Accessibility can reach none of them right now.
    ///
    /// "On screen" rather than "assigned to the current Space", because a window
    /// can belong to the current Space without being shown. Browser Commander
    /// had three: one on Space 12, one assigned to the current Space but not on
    /// screen, and a leftover on no Space. Counting the second as reachable sent
    /// the app to `activate()`, which took focus for nothing.
    ///
    /// Windows that belong to no Space are leftovers and are ignored. False
    /// whenever the answer is not known (`WindowSpaces` unavailable, no current
    /// Space, no windows), which keeps the caller's behaviour as it was.
    private nonisolated static func layer0WindowIDs(for pid: pid_t, options: CGWindowListOption) -> [CGWindowID] {
        let info = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
        return info.compactMap { entry in
            guard (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (entry[kCGWindowLayer as String] as? Int) == 0 else { return nil }
            return (entry[kCGWindowNumber as String] as? CGWindowID)
                ?? (entry[kCGWindowNumber as String] as? Int).map { CGWindowID($0) }
        }
    }

    nonisolated static func isParkedOnAnotherSpace(pid: pid_t) -> Bool {
        guard WindowSpaces.isAvailable else { return false }
        let current = WindowSpaces.currentSpaces()
        guard !current.isEmpty else { return false }
        guard layer0WindowIDs(for: pid, options: [.optionOnScreenOnly, .excludeDesktopElements]).isEmpty else {
            return false
        }
        return layer0WindowIDs(for: pid, options: [.optionAll, .excludeDesktopElements]).contains { id in
            let spaces = WindowSpaces.spaces(of: id)
            return !spaces.isEmpty && Set(spaces).isDisjoint(with: current)
        }
    }

    /// Returns true when the process owns a real window residing on a macOS native
    /// full-screen Space (Space type 2 or 4).
    nonisolated static func isOnFullScreenSpace(pid: pid_t) -> Bool {
        guard WindowSpaces.isAvailable,
              let fullScreenIDs = WindowSpaces.fullScreenSpaceIDs(),
              !fullScreenIDs.isEmpty else { return false }
        return layer0WindowIDs(for: pid, options: [.optionAll, .excludeDesktopElements]).contains { id in
            WindowSpaces.spaces(of: id).contains(where: fullScreenIDs.contains)
        }
    }

    // MARK: - Public API

    /// Switches between the automatic live layout and named saved sessions.
    /// Saved Sessions always opens on the live layout so the center pane never
    /// starts without a meaningful selection.
    func setAutoSaveEnabled(_ enabled: Bool) {
        guard store.autoSaveEnabled != enabled else { return }

        clearAutoLayoutWindowTracking()
        store.autoSaveEnabled = enabled
        selectedSnapshotKey = enabled ? nil : Self.liveKey
        selectedAutoSaveEntryID = nil
        selectedRecordID = nil
        selectedAppBundleID = nil
        persist()

        // Fn and Caps Lock are restore shortcuts for saved sessions. Auto Layout
        // owns automatic placement, so never leave the global event tap active
        // while that mode is selected. setup() has the same guard as a backstop
        // for settings changes and delayed permission retries.
        if enabled {
            QuickKeyRestoreManager.shared.teardown()
        } else if store.quickKeyRestoreEnabled {
            QuickKeyRestoreManager.shared.setup()
        }

        // A mode change starts a new context for the activity panel. Clear both
        // the previous history and any setup/teardown entry created above so
        // auto-layout captures and session restores do not mix together.
        clearEvents()
        if enabled, isTracking {
            scheduleAXEventFlush(delay: 0, urgent: true)
        }
    }

    func startTracking() {
        guard !isTracking else { return }
        isTracking = true
        isFocusedOnNonDesktopSpace = !WindowSpaces.isCurrentSpaceDesktop()

        // Observe screen changes (display connect/disconnect)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // Observe screen lock and unlock state
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenLockedReceived),
            name: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenUnlockedReceived),
            name: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleTestWelcomeNotchNotification),
            name: NSNotification.Name("com.netanel.remembermywindows.triggerWelcomeNotch"),
            object: nil
        )

        // Observe Exposé / Mission Control / Show Desktop states to suppress captures
        let overviewNotifications = [
            "com.apple.expose.awake",
            "com.apple.expose.front.awake",
            "com.apple.showdesktop.awake"
        ]
        for name in overviewNotifications {
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(overviewDidBegin),
                name: NSNotification.Name(name),
                object: nil
            )
        }

        let overviewExitNotifications = [
            "com.apple.expose.cancelled",
            "com.apple.expose.front.cancelled",
            "com.apple.showdesktop.cancelled"
        ]
        for name in overviewExitNotifications {
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(overviewDidEnd),
                name: NSNotification.Name(name),
                object: nil
            )
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidResignActive),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidBecomeActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        // Location updates removed per user request

        // Observe ALL existing and new windows via accessibility / polling
        observeRunningApps()

        // Also watch for new apps launching
        // The accessibility tree only describes windows on the Space in front of
        // the user, so a restore cannot reach the rest. This is the moment they
        // become reachable.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil)

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )

        // Watch for apps terminating so we can remove their AX observers
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        // Track which app is frontmost — critical for diagnosing AX cache invalidations
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appFocusChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        // A hidden app shown again may have windows held until shown.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appUnhidden(_:)),
            name: NSWorkspace.didUnhideApplicationNotification,
            object: nil
        )

        if store.usePollingMode {
            startPolling()
        } else {
            startAXObservers()
        }

        log("Monitoring started (\(store.usePollingMode ? "polling" : "event-driven") mode)", level: .necessary, type: .system)
    }

    /// Marks the first live layout capture as complete and publishes the state
    /// used by the launch UI. A capture with zero windows still counts: the
    /// WindowServer answered successfully and the desktop may simply be empty.
    private func markWindowServerReady() {
        guard !isLiveLayoutServerReady else { return }
        isLiveLayoutServerReady = true
        isWindowServerInitializing = false
    }

    func stopTracking() {
        if store.autoSaveEnabled, let ownBundleID = Bundle.main.bundleIdentifier {
            rememberTerminatingAppDefault(bundleID: ownBundleID)
        }
        // First, before anything is torn down. `applicationWillTerminate` calls
        // this, and the flush observer registered for that same notification is
        // removed a few lines below — during the very post that should trigger
        // it. Notification delivery order is not guaranteed, so relying on the
        // observer to win that race would make the commonest exit, Command+Q,
        // the one that loses the last arrangement. The observer stays as a
        // backstop for the paths that do not come through here.
        autoSaveStore?.flush()

        isTracking = false
        trackingTask?.cancel()
        axEventDebounceTask?.cancel()
        windowDestructionResolutionTask?.cancel()
        windowDestructionResolutionTask = nil
        pendingWindowDestructions.removeAll()
        clearAutoLayoutWindowTracking()
        isAXFlushScheduled = false
        lastAXCaptureDate = nil
        axIdleCaptureInterval = 2
        stopAllAXObservers()
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        log("Monitoring stopped", level: .necessary, type: .system)
    }

    /// Called when the user toggles polling mode in Settings — restarts tracking with the new strategy.
    func restartTracking() {
        guard isTracking else { return }
        // Tear down only the capture strategy, leaving workspace observers intact
        trackingTask?.cancel()
        axEventDebounceTask?.cancel()
        isAXFlushScheduled = false
        lastAXCaptureDate = nil
        axIdleCaptureInterval = 2
        stopAllAXObservers()
        if store.usePollingMode {
            startPolling()
            log("Switched to polling mode", level: .necessary, type: .system)
        } else {
            startAXObservers()
            log("Switched to event-driven mode", level: .necessary, type: .system)
        }
    }

    /// True if saving right now would update an existing session rather than creating a new one.
    var willUpdateSession: Bool {
        let fp = currentFingerprint
        return store.snapshots.values.contains { !$0.isAutoSave && $0.screenKey == fp.key }
    }

    var isUpdateRestricted: Bool {
        let fp = currentFingerprint
        
        // If the user has selected a specific saved session
        if let selectedKey = selectedSnapshotKey,
           selectedKey != WindowManager.liveKey,
           let selectedSnap = store.snapshots[selectedKey] {
            
            let snapFP = ScreenFingerprint.from(key: selectedSnap.screenKey)
            
            // 1. Physical Mismatch: If models match but UUIDs differ, restrict update
            let currentUUIDs = Set(fp.displays.compactMap { $0.uuid })
            let snapUUIDs = Set(snapFP.displays.compactMap { $0.uuid })
            if fp.modelKey == snapFP.modelKey && currentUUIDs != snapUUIDs {
                return true
            }

            // 2. Single-screen session while multiple screens connected
            if fp.displays.count >= 2 && snapFP.displays.count == 1 {
                return true
            }
        }
        
        return false
    }

    /// The snapshot that `restoreNow()` will restore based on current displays.
    var currentApplicableSnapshot: LayoutSnapshot? {
        let fp = currentFingerprint
        if let defaultID = store.defaultSnapshotIDs[fp.key],
           let snap = store.snapshots[defaultID], !snap.isAutoSave {
            return snap
        } else {
            return store.snapshots.values
                .filter { $0.screenKey == fp.key && !$0.isAutoSave }
                .sorted { $0.updatedAt > $1.updatedAt }
                .first
        }
    }

    func saveNow(named snapshotName: String? = nil) {
        // A fresh press is entitled to try for a location again.
        locationWaitGaveUp = false
        cancelLocationWaitBackstop()

        guard store.saveLocationEnabled else {
            performSave(named: snapshotName)
            return
        }

        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            pendingSaveName = snapshotName
            isWaitingForLocationPermission = true
            locationManager.requestWhenInUseAuthorization()
            log("Waiting for location permission before saving...", level: .moderate, type: .system)
            statusMessage = "Waiting for location permission…"
            armLocationWaitBackstop(Self.locationPermissionWaitLimit, reason: "location permission")
            return
        }
        
        performSave(named: snapshotName)
    }

    func requestLocationPermission() {
        isWaitingForLocationPermission = true
        locationManager.requestWhenInUseAuthorization()
    }

    private func performSave(named snapshotName: String?) {
        let fp = ScreenFingerprint.current()
        
        // Use previously captured windows if we are resuming from a location update
        let windows: [WindowRecord]
        if let pending = pendingCapturedWindows, let pFP = pendingFP, pFP.key == fp.key {
            windows = pending
            log("🔄 Resuming save with \(windows.count) preserved window records", level: .moderate, type: .system)
        } else {
            windows = captureAllWindows(for: fp)
        }
        
        // Include native full-screen windows so they can be restored as full screen
        let filteredWindows = windows
        
        // Ensure we have latest location if possible
        let status = locationManager.authorizationStatus
        let isAuthorized = store.saveLocationEnabled && status != .notDetermined && status != .denied && status != .restricted
        
        if isAuthorized && !isWaitingForLocationUpdate && !locationWaitGaveUp {
            // If location is nil OR older than 60 seconds, request a fresh one for manual save
            let isStale = currentLocation == nil || (lastLocationTimestamp?.timeIntervalSinceNow ?? -1000) < -60
            
            if isStale {
                pendingSaveName = snapshotName
                pendingSaveUpdate = (snapshotName == nil)
                pendingCapturedWindows = windows
                pendingFP = fp
                isWaitingForLocationUpdate = true
                
                // Note: We DON'T clear currentLocation here anymore to avoid UI flickering, 
                // but we wait for the fresh update below.
                
                locationManager.requestLocation()
                log("📍 Requesting fresh location before saving...", level: .moderate, type: .system)
                statusMessage = "Locating…"
                armLocationWaitBackstop(Self.locationFixWaitLimit, reason: "a location fix")
                return
            }
        }
        
        // Clear pending state after we have location (or decided we don't need it)
        isWaitingForLocationUpdate = false
        pendingCapturedWindows = nil
        pendingFP = nil
        // This save is past the point where it could park, so the suppression
        // has done its job and must not leak into the next one.
        locationWaitGaveUp = false
        cancelLocationWaitBackstop()

        // ── Check for an existing saved session for this EXACT screen config ────
        let existingEntry = store.snapshots
            .filter { !$0.value.isAutoSave && $0.value.screenKey == fp.key }
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .first

        if let (existingKey, existingSnapshot) = existingEntry {
            // ── UPDATE existing session (Exact match) ───────────────────────────
            let runningBundleIDs = Set(NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular || $0.activationPolicy == .accessory }
                .compactMap { $0.bundleIdentifier ?? $0.localizedName })

            // Keep old records only for apps that are NOT currently running
            var mergedRecords = existingSnapshot.records.filter { record in
                let appID = record.windowID.appBundleID
                return !runningBundleIDs.contains(appID)
            }
            
            // Append all currently captured windows
            mergedRecords.append(contentsOf: filteredWindows)

            var updated = existingSnapshot
            updated.records  = mergedRecords
            updated.updatedAt = Date()
            
            // Also update location if we have a fresh one and the snapshot lacks it or it's old
            if let loc = currentLocation {
                updated.location = LocationInfo(
                    latitude: loc.coordinate.latitude,
                    longitude: loc.coordinate.longitude,
                    address: updated.location?.address // Keep existing address for now, geocoder will update it
                )
            }
            
            store.snapshots[existingKey] = updated
            persist()

            // Trigger geocoder update for the updated session as well
            if let loc = currentLocation {
                updateSnapshotLocation(key: existingKey, location: loc)
            }

            // Build human-readable diff details
            let oldIDsForRunningApps = Set(existingSnapshot.records
                .filter { runningBundleIDs.contains($0.windowID.appBundleID) }
                .map { $0.windowID })
            let newIDs = Set(filteredWindows.map { $0.windowID })
            
            let addedRecords = filteredWindows.filter { !oldIDsForRunningApps.contains($0.windowID) }
            let removedRecords = existingSnapshot.records.filter { 
                runningBundleIDs.contains($0.windowID.appBundleID) && !newIDs.contains($0.windowID) 
            }

            let addedNames = addedRecords.map { $0.windowID.displayName }
            let removedNames = removedRecords.map { $0.windowID.displayName }
            var diffLines: [String] = []
            for n in addedNames { diffLines.append("➕ \(n)") }
            for n in removedNames { diffLines.append("➖ \(n)") }

            let summary: String
            if addedNames.isEmpty && removedNames.isEmpty {
                summary = "Positions updated"
            } else {
                var parts: [String] = []
                if !addedNames.isEmpty { parts.append("\(addedNames.count) added") }
                if !removedNames.isEmpty { parts.append("\(removedNames.count) removed") }
                parts.append("positions updated")
                summary = parts.joined(separator: ", ")
            }

            log("Session updated: '\(updated.name)' — \(summary)", level: .moderate,
                type: .manualSave,
                details: diffLines.isEmpty ? filteredWindows.map { formatWindowDetail(record: $0) } : diffLines)
            statusMessage = "Updated '\(updated.name)' · \(summary)"
            return
        }

        // ── Check if we have a session for the same hardware but DIFFERENT geometry ──
        let sameHardwareDiffGeometry = store.snapshots.values
            .filter { !$0.isAutoSave && ScreenFingerprint.from(key: $0.screenKey).hardwareKey == fp.hardwareKey }
            .sorted { $0.updatedAt > $1.updatedAt }
            .first

        if let matchingHardware = sameHardwareDiffGeometry {
            log("Detected geometry change for '\(matchingHardware.name)'. Saving as a NEW session.", level: .moderate, type: .system)
        }

        // ── CREATE new session ───────────────────────────────────────────────────
        let newID = UUID().uuidString
        var snapshot = LayoutSnapshot(
            id: UUID(uuidString: newID) ?? UUID(),
            name: snapshotName ?? defaultName(for: fp),
            screenKey: fp.key,
            readableScreenKey: fp.readableName,
            records: [],
            createdAt: Date(),
            updatedAt: Date(),
            location: nil,
            isAutoSave: false
        )

        if let loc = currentLocation {
            snapshot.location = LocationInfo(
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude,
                address: nil
            )
            updateSnapshotLocation(key: newID, location: loc)
        }
        filteredWindows.forEach { snapshot.upsert($0) }
        store.snapshots[newID] = snapshot
        persist()
        let details = filteredWindows.map { formatWindowDetail(record: $0) }
        log("Snapshot saved: \(snapshot.name)", level: .necessary, type: .manualSave, details: details)
        statusMessage = "Saved layout '\(snapshot.name)'"
    }

    /// Triggers an automatic full restore upon application launch once the live layout server is ready.
    func triggerLaunchRestoreIfNeeded() {
        guard !didPerformLaunchRestore else { return }
        guard UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") else { return }

        let fp = ScreenFingerprint.current()
        // Asks the one place that knows how to choose, so the Auto layout wins
        // here exactly as it does after a display change. This used to look only
        // at hand-saved sessions, which made launching the app revert the desk to
        // a checkpoint that could be days old — the opposite of what the setting
        // promises, and the first thing a tester hit.
        guard automaticRestoreSnapshot() != nil else {
            log("Launch restore: No saved layout for current display configuration (\(fp.readableName)), skipping auto-restore.", level: .moderate, type: .system)
            didPerformLaunchRestore = true
            return
        }

        didPerformLaunchRestore = true
        autoSaveStore?.discardPendingMovement(reason: "launch full restore scheduled")
        log("Live layout server ready. Scheduling launch full restore after settling delay...", level: .necessary, type: .restore)

        // Held from the moment the restore is scheduled, not from the moment it
        // starts. Only this branch raises it: the two guards above return without
        // scheduling anything, and a capture taken when no restore is coming is
        // the arrangement the user left the machine in, which is worth keeping.
        //
        // The delay below is the reason the hold cannot wait for `restore`. The
        // capture that schedules this is still executing, and any further capture
        // during the settling delay sees the desk the restore is about to replace.
        restoresInFlight += 1
        invalidateCoordinatedShrinkBaseline()

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // Released here rather than by `restore`, which raises a hold of its
            // own before this one drops, so the two never leave a gap.
            defer { self.restoresInFlight -= 1 }
            // 1.75s settling delay to allow login apps to finish opening windows
            try? await Task.sleep(nanoseconds: 1_750_000_000)

            guard self.isTracking else { return }
            self.log("🚀 Initiating launch full restore...", level: .necessary, type: .restore)
            self.restoreNow(automatic: true)
        }
    }

    /// Restore saved layout for the current screen config.
    /// Prefers the user-marked default; falls back to the most recent saved session.
    /// - Parameter automatic: true when nothing asked for this directly — a
    ///   display reconnecting, for instance. Those honour the Auto layout when
    ///   it is switched on. A restore the user asked for stays as it was.
    func restoreNow(animated: Bool? = nil, triggerSubtitle: String? = nil, automatic: Bool = false) {
        restoreNow(
            animated: animated,
            triggerSubtitle: triggerSubtitle,
            automatic: automatic,
            displayConnectionRequest: nil
        )
    }

    private func restoreNow(
        animated: Bool? = nil,
        triggerSubtitle: String? = nil,
        automatic: Bool,
        displayConnectionRequest: DisplayConnectionRestoreRequest?,
        displayRestoreToken: DisplayRestoreToken? = nil
    ) {
        if let displayRestoreToken,
           !validateDisplayRestore(displayRestoreToken, stage: "layout selection") {
            return
        }

        if automatic || store.autoSaveEnabled {
            // Ask the one place that knows how to choose. Reading
            // autoLayoutSnapshot directly here is what made a reconnected
            // display restore nothing: that property only ever looks at the
            // newest capture, which after a display change belongs to the setup
            // just left, so it matched no fingerprint and there was no route to
            // the capture that did belong here. The duplicated saved-snapshot
            // fallback that used to follow is character-for-character
            // currentApplicableSnapshot, which is the last thing
            // automaticRestoreSnapshot() tries anyway.
            guard let source = automaticRestoreSnapshot() else {
                statusMessage = "No saved layout for current display config"
                deliverDisplayConnectionNotification(displayConnectionRequest, showHelloPill: false)
                return
            }
            if let displayRestoreToken {
                guard source.snapshot.screenKey == displayRestoreToken.screenKey,
                      validateDisplayRestore(displayRestoreToken, stage: "selected layout") else {
                    log(
                        "Skipping display restore: selected layout key \(source.snapshot.screenKey) does not match expected key \(displayRestoreToken.screenKey)",
                        level: .moderate,
                        type: .restore
                    )
                    return
                }
            }
            let displayConnection = prepareDisplayConnectionRestore(
                displayConnectionRequest,
                layoutID: source.snapshot.id.uuidString
            )
            if source.isAuto {
                log("Restoring the Auto layout rather than a saved session — Auto is switched on",
                    level: .necessary, type: .autoSave)
            }
            restore(snapshot: source.snapshot,
                    animated: animated ?? store.restoreAnimated,
                    skipCommandSend: source.isAuto || store.autoSaveEnabled,
                    triggerSubtitle: triggerSubtitle,
                    displayConnection: displayConnection,
                    displayRestoreToken: displayRestoreToken)
            return
        }
        let fp = ScreenFingerprint.current()
        let candidate: LayoutSnapshot?
        if let defaultID = store.defaultSnapshotIDs[fp.key],
           let snap = store.snapshots[defaultID], !snap.isAutoSave {
            candidate = snap
        } else {
            candidate = store.snapshots.values
                .filter { $0.screenKey == fp.key && !$0.isAutoSave }
                .sorted { $0.updatedAt > $1.updatedAt }
                .first
        }
        guard let snapshot = candidate else {
            statusMessage = "No saved layout for current display config"
            deliverDisplayConnectionNotification(displayConnectionRequest, showHelloPill: false)
            return
        }
        if let displayRestoreToken {
            guard snapshot.screenKey == displayRestoreToken.screenKey,
                  validateDisplayRestore(displayRestoreToken, stage: "selected saved session") else {
                log(
                    "Skipping display restore: selected layout key \(snapshot.screenKey) does not match expected key \(displayRestoreToken.screenKey)",
                    level: .moderate,
                    type: .restore
                )
                return
            }
        }
        let displayConnection = prepareDisplayConnectionRestore(
            displayConnectionRequest,
            layoutID: snapshot.id.uuidString
        )
        let anim = animated ?? store.restoreAnimated
        restore(
            snapshot: snapshot,
            animated: anim,
            triggerSubtitle: triggerSubtitle,
            displayConnection: displayConnection,
            displayRestoreToken: displayRestoreToken
        )
    }

    private func prepareDisplayConnectionRestore(
        _ request: DisplayConnectionRestoreRequest?,
        layoutID: String
    ) -> DisplayConnectionRestoreContext? {
        guard let request else { return nil }
        guard validateDisplayRestore(request.token, stage: "connection notification") else { return nil }
        let showHelloPill = shouldShowHelloPillForDisplayConnectionRestore(layoutID: layoutID)
        deliverDisplayConnectionNotification(request, showHelloPill: showHelloPill)
        return DisplayConnectionRestoreContext(title: request.title, showHelloPill: showHelloPill)
    }

    private func deliverDisplayConnectionNotification(
        _ request: DisplayConnectionRestoreRequest?,
        showHelloPill: Bool
    ) {
        guard let request else { return }
        guard !store.welcomeNotchPillEnabled else { return }
        if request.sendsSystemNotification {
            deliverNotification(
                type: .displayChange,
                title: request.title,
                subtitle: "Restoring layout...",
                suppressNotch: showHelloPill
            )
        } else if !showHelloPill {
            // A restore held until unlock had no display-change Notification
            // Center alert before the lock. Keep that behavior while retaining
            // the usual notch fallback when the Hello pill will not take its place.
            deliverDisplayConnectionNotchFallback(title: request.title)
        }
    }

    private func deliverDisplayConnectionNotchFallback(title: String) {
        deliverNotification(
            type: .displayChange,
            title: title,
            subtitle: "Restoring layout...",
            suppressSystemNotification: true
        )
    }

    private func shouldShowHelloPillForDisplayConnectionRestore(layoutID: String) -> Bool {
        let notificationsEnabled = UserDefaults.standard.object(forKey: "masterNotificationsEnabled") as? Bool ?? true
        let notchNotificationsEnabled = UserDefaults.standard.object(forKey: "showNotchNotification") as? Bool ?? true
        guard notificationsEnabled,
              notchNotificationsEnabled,
              !isScreenLocked,
              store.notchNotifyOnFullRestore else { return false }

        return evaluateWelcomeNotchPill(for: layoutID)
    }

    /// Checks if a snapshot can be restored based on current screen configuration.
    /// Returns false if the snapshot requires external screens that are not currently connected.
    func canRestore(snapshot: LayoutSnapshot) -> Bool {
        // If the screen config matches exactly, it's always restorable
        if snapshot.screenKey == currentFingerprint.key {
            return true
        }

        let currentScreenNames = NSScreen.screens.map { $0.localizedName }
        
        // Find all screens used in the snapshot that are external
        let requiredExternalNames = Set(snapshot.records.compactMap { $0.screenName })
            .filter { name in
                let lower = name.lowercased()
                return !lower.contains("built-in") && !lower.contains("retina display")
            }

        for name in requiredExternalNames {
            if !currentScreenNames.contains(name) {
                // An external screen required by this snapshot is not detected
                return false
            }
        }

        return true
    }

    func restore(key: String, animated: Bool? = nil) {
        guard let snapshot = store.snapshots[key] else { return }
        
        if !canRestore(snapshot: snapshot) {
            log("Cannot restore: required external screens missing", level: .moderate, type: .system)
            statusMessage = "Restore failed: External screen not detected"
            return
        }

        let anim = animated ?? store.restoreAnimated
        restore(snapshot: snapshot, animated: anim)
    }

    func restore(snapshot: LayoutSnapshot, animated: Bool? = nil, specificAppBundleID: String? = nil, isAppLaunch: Bool = false, showNotification: Bool = true, skipCommandSend: Bool = false, triggerSubtitle: String? = nil, completion: (@MainActor () -> Void)? = nil) {
        if !canRestore(snapshot: snapshot) {
            log("Cannot restore: required external screens missing", level: .moderate, type: .system)
            statusMessage = "Restore failed: External screen not detected"
            return
        }
        let anim = animated ?? store.restoreAnimated
        restore(snapshot: snapshot, animated: anim, specificAppBundleID: specificAppBundleID, isAppLaunch: isAppLaunch, showNotification: showNotification, skipCommandSend: skipCommandSend, triggerSubtitle: triggerSubtitle, completion: completion)
    }

    @objc private func appFocusChanged(_ note: Notification) {
        if isOverviewActive {
            isOverviewActive = false
        }
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let name = app.localizedName ?? "Unknown App"
        // Focus changes can sometimes signal that an app has moved to a different Space,
        // which might invalidate our AX frame cache for that PID.
        log("🎯 Focus changed: \(name)", level: .verbose, type: .system)
        // Un-minimising a window brings its app forward, so this is when a
        // window held until shown usually becomes visible.
        restoreShownHeldApps(reason: "\(name) came forward")
    }

    @objc private func appUnhidden(_ note: Notification) {
        let name = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.localizedName ?? "an app"
        restoreShownHeldApps(reason: "\(name) was shown")
    }



    /// Brings the app with the given bundle ID above all other windows.
    func bringAppToFront(bundleID: String) {
        lastFullRestoreBundleIDs.insert(bundleID)
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == bundleID || $0.localizedName == bundleID
        }) else {
            log("Bring to front: '\(bundleID)' not running", level: .moderate, type: .system)
            return
        }
        
        if app.isActive {
            log("'\(app.localizedName ?? bundleID)' is already in front, skipping activation", level: .verbose, type: .system)
            return
        }
        
        // 1. Try standard activation
        app.activate()
        
        // 2. Try Workspace openApplication (often more aggressive)
        if let url = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        }
        
        log("Brought '\(app.localizedName ?? bundleID)' to front", level: .moderate, type: .system)
    }

    /// Sets the preferred app to bring to front for a specific layout.
    func setForegroundApp(key: String, bundleID: String) {
        guard var snap = store.snapshots[key] else { return }
        // Toggle: if already set to this app, clear it; otherwise set it
        if snap.foregroundBundleID == bundleID {
            snap.foregroundBundleID = nil
            log("Cleared foreground app for session", level: .moderate, type: .system)
        } else {
            snap.foregroundBundleID = bundleID
            log("Set foreground app to '\(bundleID)' for session", level: .moderate, type: .system)
        }
        store.snapshots[key] = snap
        persist()
    }

    /// Sets or toggles the preferred app to bring to front for an Auto Layout display configuration.
    func setAutoLayoutForegroundApp(screenKey: String, bundleID: String) {
        guard let store = autoSaveStore else { return }
        if store.foregroundApp(forScreenKey: screenKey) == bundleID {
            store.setForegroundApp(nil, forScreenKey: screenKey)
            log("Cleared auto-layout foreground app for display", level: .moderate, type: .system)
        } else {
            store.setForegroundApp(bundleID, forScreenKey: screenKey)
            bringAppToFront(bundleID: bundleID)
            log("Set auto-layout foreground app to '\(bundleID)' for display", level: .moderate, type: .system)
        }
        objectWillChange.send()
    }

    func deleteSnapshot(key: String) {
        if let snap = store.snapshots[key] {
            store.snapshots.removeValue(forKey: key)
            if store.defaultSnapshotIDs[snap.screenKey] == key {
                store.defaultSnapshotIDs.removeValue(forKey: snap.screenKey)
                // Don't automatically assign a new default; let the next auto-save create a fresh one if needed
            }
            if selectedSnapshotKey == key {
                selectedSnapshotKey = nil
            }
            persist()
            log("Session deleted: \(snap.name)", level: .moderate, type: .system)
        }
    }

    func removeAppFromSnapshot(key: String, windowID: WindowID) {
        if var snap = store.snapshots[key] {
            snap.records.removeAll { $0.windowID.appBundleID == windowID.appBundleID }
            snap.commandExcludedBundleIDs.remove(windowID.appBundleID)
            store.snapshots[key] = snap
            persist()
            log("Removed '\(windowID.displayName)' from session: \(snap.name)", level: .moderate, type: .system)
        }
    }

    /// Captures the live window positions of the specified application and updates (or adds) them in the active session layout.
    func updateOrAddAppInActiveSnapshot(bundleID: String) {
        let fp = ScreenFingerprint.current()
        let applicableID = currentApplicableSnapshot?.id
        let activePair = store.snapshots.first(where: { $0.value.id == applicableID })
            ?? (selectedSnapshotKey != nil ? store.snapshots.first(where: { $0.key == selectedSnapshotKey! }) : nil)
            ?? store.snapshots.first(where: { $0.value.screenKey == fp.key && !$0.value.isAutoSave })
            ?? store.snapshots.first
        
        guard let (key, snapToUpdate) = activePair else { return }
        var snap = snapToUpdate
        
        // Only save the frontmost (first) window — exactly 1 record per app in the layout.
        // Restore broadcasts this single position to ALL currently open windows of the app.
        let allCaptured = captureWindowsForApp(bundleID: bundleID, fp: fp)
        let appName = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })?.localizedName ?? bundleID

        guard let frontmostRecord = allCaptured.first else {
            log("Could not add '\(appName)': No open window detected", level: .necessary, type: .system)
            deliverNotification(type: .snapshotUpdate, title: "Cannot Add \(appName)", subtitle: "No open window detected", isCompact: true, bundleID: bundleID)
            return
        }

        let wasAlreadyPresent = snap.records.contains { $0.windowID.appBundleID == bundleID }
        
        // Replace all existing records for this app with the single frontmost window
        snap.records.removeAll { $0.windowID.appBundleID == bundleID }
        snap.records.append(frontmostRecord)
        snap.updatedAt = Date()
        
        store.snapshots[key] = snap
        persist()
        objectWillChange.send()
        
        let actionName = wasAlreadyPresent ? "Updated" : "Added"
        log("\(actionName) '\(appName)' in active layout session: \(snap.displayName)", level: .necessary, type: .system)
        
        deliverNotification(type: .snapshotUpdate, title: "\(appName) \(actionName)", subtitle: snap.displayName, isCompact: true, bundleID: bundleID)
    }

    /// Captures live window records for a specific app.
    /// Uses a direct CGWindowList read (always accurate regardless of focus) for screen detection,
    /// then cross-references with the AX cache only for full-screen flag and ghost filtering.
    private func captureWindowsForApp(bundleID: String, fp: ScreenFingerprint) -> [WindowRecord] {
        // --- Primary path: read live CG windows for this app and detect screen from real coords ---
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else {
            return []
        }
        let targetPID = app.processIdentifier
        guard let windowList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let screens = NSScreen.screens
        let primaryScreenHeight = screens.first?.frame.height ?? 0
        let appName = app.localizedName ?? bundleID

        // Collect live CG windows for this app (layer 0, >50×50, alpha >0.01)
        struct LiveWindow {
            let cgFrame: CGRect      // CG coords (top-left origin)
            let appKitFrame: CGRect  // AppKit coords (bottom-left origin)
            let title: String
            let windowNumber: Int
            let isOnScreen: Bool
        }

        var liveWindows: [LiveWindow] = []
        for entry in windowList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid == targetPID else { continue }
            guard let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat,
                  let h = bounds["Height"] as? CGFloat,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  layer == 0, w > 50, h > 50 else { continue }
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 else { continue }
            let title = entry[kCGWindowName as String] as? String ?? ""
            let windowNum = entry[kCGWindowNumber as String] as? Int ?? Int.max
            let isOnScreen = entry[kCGWindowIsOnscreen as String] as? Bool ?? false
            let cgFrame = CGRect(x: x, y: y, width: w, height: h)
            let appKitFrame = CGRect(x: x, y: primaryScreenHeight - y - h, width: w, height: h)
            liveWindows.append(LiveWindow(cgFrame: cgFrame, appKitFrame: appKitFrame,
                                          title: title, windowNumber: windowNum, isOnScreen: isOnScreen))
        }

        // Prefer on-screen windows (off-screen ones may be minimized / on another Space).
        let candidates = liveWindows.filter { $0.isOnScreen }.isEmpty ? liveWindows : liveWindows.filter { $0.isOnScreen }

        guard !candidates.isEmpty else {
            // Nothing visible at all — fall back to the general captureAllWindows path
            let allRecords = captureAllWindows(for: fp, silent: true)
            return allRecords.filter { $0.windowID.appBundleID == bundleID }
        }

        // Build AX isFullScreen map by querying the app's AX element fresh (skip cache for accuracy)
        var axFullScreenFlags: [Int: Bool] = [:] // indexed by window position order
        let axApp = WindowManager.createAXElement(for: targetPID)
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let axWins = windowsRef as? [AXUIElement] {
            for (i, win) in axWins.enumerated() {
                var fsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
                   let fs = fsRef as? Bool {
                    axFullScreenFlags[i] = fs
                }
            }
        }

        // Convert candidates → WindowRecords, picking screen from appKitFrame intersection
        var records: [WindowRecord] = []
        for (idx, win) in candidates.enumerated() {
            let screen = screens.max(by: { s1, s2 in
                s1.frame.intersection(win.appKitFrame).area < s2.frame.intersection(win.appKitFrame).area
            })
            let wid = WindowID(appBundleID: bundleID, appName: appName, windowTitle: win.title, appWindowIndex: idx)
            let windowNumber = win.windowNumber
            let cgWindowID = windowNumber > 0 ? CGWindowID(exactly: windowNumber) : nil
            var record = WindowRecord(
                id: UUID(),
                windowID: wid,
                cgWindowID: cgWindowID,
                globalFrame: win.appKitFrame,
                screenKey: fp.key,
                screenFrame: screen?.frame,
                screenName: screen?.localizedName ?? "Unknown Screen",
                savedAt: Date(),
                zIndex: idx
            )
            if axFullScreenFlags[idx] == true {
                record.isNativeFullScreen = true
                record.isFullScreenMode = true
            }
            records.append(record)
        }
        return records
    }


    func toggleCommandExclusion(key: String, bundleID: String) {
        guard var snap = store.snapshots[key] else { return }
        if snap.commandExcludedBundleIDs.contains(bundleID) {
            snap.commandExcludedBundleIDs.remove(bundleID)
            log("App '\(bundleID)' is now EXCLUDED from command triggers", level: .moderate, type: .system)
        } else {
            snap.commandExcludedBundleIDs.insert(bundleID)
            log("App '\(bundleID)' is now INCLUDED in command triggers", level: .moderate, type: .system)
        }
        store.snapshots[key] = snap
        persist()
    }

    func renameSnapshot(key: String, newName: String) {
        store.snapshots[key]?.name = newName
        persist()
    }

    func makeDefault(key: String) {
        guard let snapshot = store.snapshots[key] else { return }
        store.defaultSnapshotIDs[snapshot.screenKey] = key
        persist()
    }

    func updateLocationAddress(key: String, newAddress: String) {
        store.snapshots[key]?.location = LocationInfo(
            latitude: store.snapshots[key]?.location?.latitude ?? 0,
            longitude: store.snapshots[key]?.location?.longitude ?? 0,
            address: newAddress
        )
        persist()
    }

    private func updateLaunchAtLogin(enabled: Bool) {
        let service = ServiceManagement.SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            log("\(enabled ? "Enabled" : "Disabled") launch at login", level: .moderate, type: .system)
        } catch {
            log("Failed to \(enabled ? "register" : "unregister") login item: \(error.localizedDescription)", level: .moderate, type: .system)
            // Revert state if it failed
            Task { @MainActor in
                self.launchAtLogin = service.status == .enabled
            }
        }
    }

    // MARK: - Tracking internals

    private func observeRunningApps() {
        let ownBundleID = Bundle.main.bundleIdentifier
        for app in NSWorkspace.shared.runningApplications
        where app.bundleIdentifier == ownBundleID {
            observeApp(app)
        }
    }

    @objc private func appLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let targetID = app.bundleIdentifier ?? app.localizedName
        let expectsLaunchAutoRestore = (store.autoSaveEnabled || store.autoRestoreOnAppOpen)
            && (targetID.flatMap { automaticRestoreSnapshot(forAppLaunch: $0) } != nil)
        if expectsLaunchAutoRestore {
            pendingAppLaunchRestores += 1
            autoSaveStore?.discardPendingMovement(reason: "app launch auto-restore scheduled")
        }

        // Configurable delay so the app's windows appear
        let delay = store.singleAppRestoreDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            defer {
                if expectsLaunchAutoRestore {
                    self.pendingAppLaunchRestores = max(0, self.pendingAppLaunchRestores - 1)
                }
            }
            self.observeApp(app)

            let canAutoRestore = (self.store.autoSaveEnabled || self.store.autoRestoreOnAppOpen) &&
                (targetID.flatMap { self.automaticRestoreSnapshot(forAppLaunch: $0) } != nil) &&
                !(self.restoresInFlight > 0 || self.isHandlingDisplayChange) &&
                !(Date().timeIntervalSince(self.lastFullRestoreTime) < 3.0 && (targetID.map { self.lastFullRestoreBundleIDs.contains($0) } ?? false))

            // In event-driven mode, attach an AX observer so we detect its future window movements
            if !self.store.usePollingMode {
                self.attachAXObserver(to: app)
                // Only trigger an immediate layout capture if we're not about to auto-restore this app
                if !canAutoRestore {
                    if self.isFocusedOnNonDesktopSpace || !WindowSpaces.isCurrentSpaceDesktop() {
                        self.isFocusedOnNonDesktopSpace = true
                        if let bid = app.bundleIdentifier ?? targetID {
                            self.pendingAppLaunchesOnOtherSpaces.insert(bid)
                        }
                        self.log("App launched while on non-desktop space (\(targetID ?? "app")) — queued for capture upon returning to desktop", level: .moderate, type: .autoSave)
                    } else {
                        self.scheduleAXEventFlush()
                    }
                }
            }

            if canAutoRestore, let targetID = targetID {
                if let source = self.automaticRestoreSnapshot(forAppLaunch: targetID) {
                    self.restore(snapshot: source.snapshot,
                                 animated: self.store.restoreAnimated,
                                 specificAppBundleID: targetID,
                                 isAppLaunch: true,
                                 showNotification: true,
                                 skipCommandSend: source.isAuto,
                                 completion: { [weak self] in
                                     // Keep same-window-count blue move captures suppressed while
                                     // the launched window finishes settling, while still letting
                                     // genuine added-window green captures land cleanly.
                                     self?.appLaunchRestoreBlueSuppressionUntil = Date().addingTimeInterval(2.5)
                                     self?.scheduleAXEventFlush(delay: 800_000_000, urgent: true)
                                 })
                }
            }
        }
    }

    /// The active Space changed, so windows a restore could not reach may be
    /// reachable now, and the live layout and Auto Layout are out of date.
    ///
    /// A Space switch, into or out of a full-screen app's Space included,
    /// changes which windows are on screen without moving, resizing, creating
    /// or destroying any of them, so no AX notification arrives and nothing
    /// asked for a capture. Measured: two switches were followed by no capture,
    /// and Auto Layout kept the previous Space's arrangement until a timed
    /// capture or an unrelated window event (issue #43). The capture goes
    /// through the usual flush, so the settle gate still waits out the Space
    /// animation and every hold on recording still applies.
    @objc private func activeSpaceChanged() {
        retryDeferredRestore(reason: "the Space changed")
        
        let initialIsDesktop = WindowSpaces.isCurrentSpaceDesktop()
        let wasNonDesktop = isFocusedOnNonDesktopSpace
        isFocusedOnNonDesktopSpace = !initialIsDesktop

        // Manual space changes (swiping between spaces, full-screen transitions, or Mission Control)
        // navigate between views rather than modifying the user's window layout.
        // Captures are only triggered by actual window movement, resizing, launch, or termination.
        isHandlingSpaceChange = true
        spaceChangeCooldownTask?.cancel()
        spaceChangeCooldownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            guard let self = self else { return }
            
            // Re-verify space type once the animation finishes settling
            let currentIsDesktop = WindowSpaces.isCurrentSpaceDesktop()
            self.isFocusedOnNonDesktopSpace = !currentIsDesktop

            // If returning from a non-desktop/full-screen space to the main desktop space,
            // trigger a clean capture of the desktop arrangement including any queued app launches.
            if (wasNonDesktop || !initialIsDesktop) && currentIsDesktop {
                let queuedLaunches = self.pendingAppLaunchesOnOtherSpaces
                if !queuedLaunches.isEmpty {
                    self.log("Returned to desktop space — flushing \(queuedLaunches.count) queued app launch(es)", level: .moderate, type: .autoSave)
                } else {
                    self.log("Returned to desktop space — capturing clean desktop layout", level: .moderate, type: .autoSave)
                }

                // Let the desktop's window list settle after the Space animation.
                // A newer Space change cancels this task; keep queued launches until
                // the delayed capture is still valid.
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                guard WindowSpaces.isCurrentSpaceDesktop() else {
                    self.isFocusedOnNonDesktopSpace = true
                    self.isHandlingSpaceChange = false
                    return
                }

                self.isFocusedOnNonDesktopSpace = false
                self.isHandlingSpaceChange = false
                self.pendingAppLaunchesOnOtherSpaces.removeAll()

                // Flush any cache wipe that was deferred while we were on a non-desktop Space.
                if self.pendingCacheWipe {
                    self.log("♻️ Flushing deferred AX cache wipe now that desktop Space is active", level: .moderate, type: .system)
                    self.cachedAXWindowsByPID.removeAll()
                    self.lastCGWindowsByPID.removeAll()
                    self.pendingCacheWipe = false
                }

                if self.hasPendingMovementWaitingForDesktop {
                    self.hasPendingMovementWaitingForDesktop = false
                    self.pendingMovementScreenKey = nil
                    if self.isAnyRestoreEngineActive {
                        self.autoSaveStore?.discardPendingMovement(reason: "restore active on desktop return")
                    } else {
                        self.log("Returned to desktop space — flushing queued window movement capture", level: .moderate, type: .autoSave)
                        self.autoSaveStore?.flushQueuedMovementFromDesktopReturn()
                    }
                }

                self.flushPendingSaves()
            } else {
                self.isHandlingSpaceChange = false
            }
        }

        if !initialIsDesktop {
            log("Space changed to full-screen / non-desktop space — pausing auto-save captures", level: .verbose, type: .autoSave)
        } else {
            log("Space changed to desktop space (deferred restores processed)", level: .verbose, type: .autoSave)
        }
    }

    /// Puts back whatever the last restore had to leave behind.
    ///
    /// A window parked on another Space has no accessibility element to set a
    /// frame on, and nothing the app can do from here creates one: activating
    /// the owning app does not bring its Space forward. Waiting until the user
    /// goes there themselves costs nothing, steals no focus, and switches no
    /// Space, and by then accessibility answers normally.
    ///
    /// Apps still out of reach stay in the queue. The queue is replaced by the
    /// next full restore and emptied when its apps quit, so it cannot outlive
    /// the arrangement it belongs to.
    func retryDeferredRestore(reason: String) {
        restoreReachableHeldApps(reason: reason)
        restoreShownHeldApps(reason: reason)
        scheduleDeferredRecheck()
    }

    /// When to look again for held apps after a Space change.
    ///
    /// Reachability is one instantaneous read of `AXWindows`, taken when the
    /// Space-change notification arrives, and accessibility does not always
    /// answer for an app at that instant. Measured 2026-09-04: two apps sat side
    /// by side on the same Space, the notification found one of them, and the
    /// other reported a window 26 milliseconds later. Nothing tried it again,
    /// because a Space change is the only trigger and it had already happened,
    /// so it stayed on the wrong display for the rest of the session.
    private static let deferredRecheckDelays: [UInt64] = [
        500_000_000, 1_500_000_000, 3_000_000_000,
    ]
    private var deferredRecheckTask: Task<Void, Never>?

    /// Looks again a few times, and stops as soon as nothing is held.
    private func scheduleDeferredRecheck() {
        guard deferredRestore != nil else { return }
        deferredRecheckTask?.cancel()
        deferredRecheckTask = Task { @MainActor [weak self] in
            for delay in Self.deferredRecheckDelays {
                try? await Task.sleep(nanoseconds: delay)
                // A cancelled sleep throws, `try?` swallows it, and the loop
                // would otherwise run every remaining round back to back.
                if Task.isCancelled { return }
                guard let self, self.deferredRestore != nil else { return }
                self.restoreReachableHeldApps(reason: "a held window became reachable")
            }
        }
    }

    private func autoLayoutKey(for record: WindowRecord) -> AutoLayoutWindowKey {
        if let cgWindowID = record.cgWindowID {
            return .cgWindow(bundleID: record.windowID.appBundleID, windowID: cgWindowID)
        }
        return .window(record.windowID)
    }

    /// Reuses a tracked identity when an app's title or AX window index changes.
    /// CG window IDs are preferred; title/index matching is only a fallback for
    /// apps that do not expose one.
    private func existingAutoLayoutKey(for record: WindowRecord) -> AutoLayoutWindowKey {
        let exactKey = autoLayoutKey(for: record)
        if trackedAutoLayoutWindows[exactKey] != nil { return exactKey }

        guard let fallback = trackedAutoLayoutWindows.first(where: { pair in
            let tracked = pair.value
            guard tracked.record.windowID.appBundleID == record.windowID.appBundleID,
                  tracked.record.cgWindowID == nil || record.cgWindowID == nil else { return false }
            return (!record.windowID.windowTitle.isEmpty &&
                    tracked.record.windowID.windowTitle == record.windowID.windowTitle)
                || tracked.record.windowID.appWindowIndex == record.windowID.appWindowIndex
        }) else {
            return exactKey
        }
        return fallback.key
    }

    private func clearAutoLayoutWindowTracking() {
        windowDestructionResolutionTask?.cancel()
        windowDestructionResolutionTask = nil
        pendingWindowDestructions.removeAll()
        trackedAutoLayoutWindows.removeAll()
        nextAutoLayoutWindowOpeningOrder = 0
        didInitializeAutoLayoutWindowOrder = false
        pendingAutoLayoutOpeningOrders.removeAll()
    }

    /// Refreshes stable frames, assigns opening order to newly observed
    /// windows, and seeds any app/display default that does not exist yet.
    private func updateAutoLayoutWindowTracking(with records: [WindowRecord],
                                               screenKey: String,
                                               readableScreenKey: String?) {
        guard store.autoSaveEnabled else { return }
        let isInitialObservation = !didInitializeAutoLayoutWindowOrder
        if isInitialObservation {
            // Windows already open when learning starts have no creation
            // events. Their first capture order is the approved fallback.
            pendingAutoLayoutOpeningOrders.removeAll()
        }

        for record in records {
            let exactKey = autoLayoutKey(for: record)
            let existingKey = existingAutoLayoutKey(for: record)
            let processID = NSWorkspace.shared.runningApplications.first {
                $0.bundleIdentifier == record.windowID.appBundleID
                    || $0.localizedName == record.windowID.appBundleID
            }?.processIdentifier

            if var tracked = trackedAutoLayoutWindows.removeValue(forKey: existingKey) {
                tracked.record = record
                tracked.processID = processID ?? tracked.processID
                trackedAutoLayoutWindows[exactKey] = tracked
            } else {
                let openingOrder = isInitialObservation
                    ? nextAutoLayoutWindowOpeningOrder
                    : pendingAutoLayoutOpeningOrders.removeValue(forKey: exactKey) ?? nextAutoLayoutWindowOpeningOrder
                trackedAutoLayoutWindows[exactKey] = TrackedAutoLayoutWindow(
                    openingOrder: openingOrder,
                    processID: processID,
                    record: record
                )
                if openingOrder >= nextAutoLayoutWindowOpeningOrder {
                    nextAutoLayoutWindowOpeningOrder = openingOrder &+ 1
                }
            }
        }
        didInitializeAutoLayoutWindowOrder = true

        let firstWindowPerApp = Dictionary(grouping: trackedAutoLayoutWindows.values.filter {
            $0.record.screenKey == screenKey
        }, by: { $0.record.windowID.appBundleID })
            .values
            .compactMap { windows in windows.min { $0.openingOrder < $1.openingOrder } }
            .sorted { $0.openingOrder < $1.openingOrder }
            .map(\.record)

        autoSaveStore?.seedAppWindowDefaults(from: firstWindowPerApp,
                                             screenKey: screenKey,
                                             readableScreenKey: readableScreenKey)
    }

    /// Polling has no individual AX destroy event, so a stable capture compares
    /// the open set with the current WindowServer result. If several vanished
    /// between polls, the oldest of them is the deterministic batch fallback.
    private func reconcilePolledAutoLayoutWindows(with records: [WindowRecord],
                                                  screenKey: String,
                                                  readableScreenKey: String?) {
        guard store.autoSaveEnabled,
              !isHandlingDisplayChange,
              !isHandlingSpaceChange,
              !isFocusedOnNonDesktopSpace,
              !isRestoreInFlight,
              WindowSpaces.isCurrentSpaceDesktop() else { return }

        updateAutoLayoutWindowTracking(with: records,
                                       screenKey: screenKey,
                                       readableScreenKey: readableScreenKey)
        let currentKeys = Set(records.map { existingAutoLayoutKey(for: $0) })
        let appBundleIDs = Set(trackedAutoLayoutWindows.values.map { $0.record.windowID.appBundleID })

        for bundleID in appBundleIDs {
            guard NSWorkspace.shared.runningApplications.contains(where: {
                $0.bundleIdentifier == bundleID || $0.localizedName == bundleID
            }) else { continue }

            let missing = trackedAutoLayoutWindows.filter { pair in
                let key = pair.key
                let tracked = pair.value
                return tracked.record.windowID.appBundleID == bundleID
                    && tracked.record.screenKey == screenKey
                    && !currentKeys.contains(key)
            }
            guard let chosen = missing.map(\.value).min(by: { $0.openingOrder < $1.openingOrder }) else { continue }
            autoSaveStore?.rememberClosedWindowAsDefault(chosen.record,
                                                         screenKey: chosen.record.screenKey,
                                                         readableScreenKey: readableScreenKey)
            for (key, _) in missing {
                trackedAutoLayoutWindows.removeValue(forKey: key)
            }
            log("Auto Layout default for \(bundleID) set from a closed window observed by polling",
                level: .verbose, type: .autoSave)
        }
    }

    /// A normal app quit uses the oldest still-open window as its default.
    /// Windows closed earlier have already been removed from this runtime map.
    private func rememberTerminatingAppDefault(bundleID: String, processID: pid_t? = nil) {
        guard store.autoSaveEnabled else { return }
        let candidates = trackedAutoLayoutWindows.values.filter { tracked in
            let belongsToApp = tracked.record.windowID.appBundleID == bundleID
                || tracked.record.windowID.appName == bundleID
            let belongsToProcess = processID == nil || tracked.processID == nil || tracked.processID == processID
            return belongsToApp && belongsToProcess
        }
        if let candidate = candidates.min(by: { $0.openingOrder < $1.openingOrder }) {
            autoSaveStore?.rememberClosedWindowAsDefault(candidate.record,
                                                         screenKey: candidate.record.screenKey,
                                                         readableScreenKey: ScreenFingerprint.from(key: candidate.record.screenKey).readableName)
            log("Auto Layout default for \(bundleID) set from its oldest still-open window",
                level: .verbose, type: .autoSave)
        }

        let trackedKeysToRemove = trackedAutoLayoutWindows.compactMap { pair -> AutoLayoutWindowKey? in
            let key = pair.key
            let tracked = pair.value
            let belongsToApp = tracked.record.windowID.appBundleID == bundleID
                || tracked.record.windowID.appName == bundleID
            let belongsToProcess = processID == nil || tracked.processID == nil || tracked.processID == processID
            return belongsToApp && belongsToProcess ? key : nil
        }
        for key in trackedKeysToRemove {
            trackedAutoLayoutWindows.removeValue(forKey: key)
        }
        let pendingKeysToRemove = pendingAutoLayoutOpeningOrders.compactMap { pair -> AutoLayoutWindowKey? in
            let key = pair.key
            switch key {
            case .cgWindow(let appID, _):
                return appID == bundleID ? key : nil
            case .window(let windowID):
                return windowID.appBundleID == bundleID ? key : nil
            }
        }
        for key in pendingKeysToRemove {
            pendingAutoLayoutOpeningOrders.removeValue(forKey: key)
        }
    }

    /// Reserves creation order as soon as AX reports a new window, before the
    /// next full geometry scan can reorder it by front-to-back stacking order.
    private func noteWindowCreated(processID: pid_t?, cgWindowID: CGWindowID?) {
        guard store.autoSaveEnabled,
              didInitializeAutoLayoutWindowOrder,
              let processID,
              let cgWindowID,
              let app = NSRunningApplication(processIdentifier: processID),
              let bundleID = app.bundleIdentifier ?? app.localizedName else { return }
        let key = AutoLayoutWindowKey.cgWindow(bundleID: bundleID, windowID: cgWindowID)
        guard trackedAutoLayoutWindows[key] == nil,
              pendingAutoLayoutOpeningOrders[key] == nil else { return }
        pendingAutoLayoutOpeningOrders[key] = nextAutoLayoutWindowOpeningOrder
        nextAutoLayoutWindowOpeningOrder &+= 1
    }

    /// AX destroy events are delayed briefly so Command-Q can be recognized as
    /// one app termination. If the app remains alive, each destroyed window is
    /// applied in event order, making the last individually closed window win.
    private func noteWindowDestroyed(processID: pid_t?,
                                     cgWindowID: CGWindowID?,
                                     title: String?) {
        guard store.autoSaveEnabled else { return }
        let processApp = processID.flatMap { NSRunningApplication(processIdentifier: $0) }
        let trackedMatch = trackedAutoLayoutWindows.first { pair in
            let tracked = pair.value
            if let cgWindowID, tracked.record.cgWindowID == cgWindowID { return true }
            return processID != nil && tracked.processID == processID
                && title.map { !$0.isEmpty && tracked.record.windowID.windowTitle == $0 } == true
        }.map(\.value)
        let bundleID = processApp?.bundleIdentifier
            ?? processApp?.localizedName
            ?? trackedMatch?.record.windowID.appBundleID
        if processID != nil, let cgWindowID,
           let app = processApp,
           let bundleID = app.bundleIdentifier ?? app.localizedName {
            pendingAutoLayoutOpeningOrders.removeValue(
                forKey: .cgWindow(bundleID: bundleID, windowID: cgWindowID)
            )
        }
        pendingWindowDestructions.append(PendingWindowDestruction(
            processID: processID,
            bundleID: bundleID,
            cgWindowID: cgWindowID,
            title: title,
            occurredAt: Date()
        ))
        scheduleWindowDestructionResolution()
    }

    private func scheduleWindowDestructionResolution() {
        guard windowDestructionResolutionTask == nil,
              let first = pendingWindowDestructions.first else { return }
        let delay = max(0.55 - Date().timeIntervalSince(first.occurredAt), 0)
        windowDestructionResolutionTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            self.windowDestructionResolutionTask = nil
            self.resolvePendingWindowDestructions()
        }
    }

    private func resolvePendingWindowDestructions() {
        guard store.autoSaveEnabled else {
            pendingWindowDestructions.removeAll()
            return
        }

        let now = Date()
        while let event = pendingWindowDestructions.first,
              now.timeIntervalSince(event.occurredAt) >= 0.55 {
            pendingWindowDestructions.removeFirst()
            let app = event.processID.flatMap { NSRunningApplication(processIdentifier: $0) }
            guard app?.isTerminated != true else {
                // The termination notification will choose from the complete
                // pre-quit open-window set and clear the remaining events.
                continue
            }
            let expectedBundleID = event.bundleID ?? app?.bundleIdentifier ?? app?.localizedName
            let candidates = trackedAutoLayoutWindows.filter { pair in
                let tracked = pair.value
                let sameProcess = event.processID == nil || tracked.processID == nil || tracked.processID == event.processID
                let sameApp = expectedBundleID == nil
                    || tracked.record.windowID.appBundleID == expectedBundleID
                    || tracked.record.windowID.appName == expectedBundleID
                return sameProcess && sameApp
            }
            let match: (key: AutoLayoutWindowKey, value: TrackedAutoLayoutWindow)?
            if let eventWindowID = event.cgWindowID {
                match = candidates.first { $0.value.record.cgWindowID == eventWindowID }
            } else if let title = event.title, !title.isEmpty {
                let titleMatches = candidates.filter { $0.value.record.windowID.windowTitle == title }
                match = event.processID == nil && titleMatches.count != 1 ? nil : titleMatches.first
            } else if event.processID != nil && candidates.count == 1 {
                match = candidates.first
            } else {
                match = nil
            }
            guard let (key, tracked) = match else { continue }
            guard let liveApp = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == tracked.record.windowID.appBundleID
                    || $0.localizedName == tracked.record.windowID.appBundleID
            }) else { continue }
            if let trackedProcessID = tracked.processID,
               trackedProcessID != liveApp.processIdentifier { continue }
            if let trackedWindowID = tracked.record.cgWindowID,
               Self.layer0WindowIDs(for: liveApp.processIdentifier, options: [.optionAll, .excludeDesktopElements]).contains(trackedWindowID) {
                // A destroyed child AX element (e.g. popover, tooltip, sheet) can lack a cgWindowID
                // and fall back to matching a single tracked window that is still open.
                continue
            }
            let bundleID = liveApp.bundleIdentifier ?? liveApp.localizedName ?? tracked.record.windowID.appBundleID

            autoSaveStore?.rememberClosedWindowAsDefault(tracked.record,
                                                         screenKey: tracked.record.screenKey,
                                                         readableScreenKey: ScreenFingerprint.from(key: tracked.record.screenKey).readableName)
            trackedAutoLayoutWindows.removeValue(forKey: key)
            log("Auto Layout default for \(bundleID) set from its last individually closed window",
                level: .verbose, type: .autoSave)
        }

        scheduleWindowDestructionResolution()
    }

    /// Restores every held app that can be reached now, and forgets it.
    private func restoreReachableHeldApps(reason: String) {
        guard let deferred = deferredRestore, !deferred.bundleIDs.isEmpty else { return }
        guard deferred.snapshot.screenKey == currentFingerprint.key else {
            log("Dropping \(deferredRestoreCount) held window(s) — the display setup changed",
                level: .moderate, type: .restore)
            deferredRestore = nil
            return
        }

        let running = NSWorkspace.shared.runningApplications
        var reachable: [String] = []
        for bundleID in deferred.bundleIDs {
            guard let app = running.first(where: {
                $0.bundleIdentifier == bundleID || $0.localizedName == bundleID
            }) else { continue }
            let element = WindowManager.createAXElement(for: app.processIdentifier)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
               let windows = value as? [AXUIElement], !windows.isEmpty {
                reachable.append(bundleID)
            }
        }

        guard !reachable.isEmpty else { return }
        log("\(reason) — restoring \(reachable.count) app(s) held from the last restore",
            level: .necessary, type: .restore)
        // Dropped from the queue before the restores run, so a re-check that
        // fires while they are still settling does not move the same window a
        // second time.
        var remaining = deferred
        for bundleID in reachable { remaining.bundleIDs.remove(bundleID) }
        deferredRestore = remaining.bundleIDs.isEmpty ? nil : remaining
        for bundleID in reachable {
            restore(snapshot: deferred.snapshot,
                    animated: store.restoreAnimated,
                    specificAppBundleID: bundleID,
                    showNotification: false,
                    skipCommandSend: true)
        }
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        if let bundleID = app.bundleIdentifier ?? app.localizedName {
            rememberTerminatingAppDefault(bundleID: bundleID, processID: pid)
        }
        let terminatedBundleIDs = Set([app.bundleIdentifier, app.localizedName].compactMap { $0 })
        pendingWindowDestructions.removeAll {
            $0.processID == pid || ($0.bundleID.map { terminatedBundleIDs.contains($0) } ?? false)
        }
        windowDestructionResolutionTask?.cancel()
        windowDestructionResolutionTask = nil
        scheduleWindowDestructionResolution()
        detachAXObserver(for: pid)
        // Invalidate AX caches for this PID so stale data doesn't linger
        cachedAXWindowsByPID.removeValue(forKey: pid)
        lastCGWindowsByPID.removeValue(forKey: pid)
        // Records are matched on bundle identifier OR localised name elsewhere
        // in this file, so clearing only the identifier left a name-keyed
        // deferral behind after its app quit — where it could later be matched
        // to a different process that happens to share the name.
        if var deferred = deferredRestore {
            var removed = false
            if let bundleID = app.bundleIdentifier, deferred.bundleIDs.remove(bundleID) != nil {
                removed = true
            }
            if let name = app.localizedName, deferred.bundleIDs.remove(name) != nil {
                removed = true
            }
            if removed {
                deferredRestore = deferred.bundleIDs.isEmpty ? nil : deferred
            }
        }
        if let bundleID = app.bundleIdentifier, var deferred = deferredRestore,
           deferred.bundleIDs.remove(bundleID) != nil {
            deferredRestore = deferred.bundleIDs.isEmpty ? nil : deferred
        }
        if var held = heldUntilShown {
            if let bundleID = app.bundleIdentifier { held.apps.removeValue(forKey: bundleID) }
            if let name = app.localizedName { held.apps.removeValue(forKey: name) }
            heldUntilShown = held.apps.isEmpty ? nil : held
        }
        // Schedule a flush so the live layout drops the terminated app's windows
        if !store.usePollingMode {
            scheduleAXEventFlush()
        }
    }

    private func observeApp(_ app: NSRunningApplication) {
        guard let pid = Optional(app.processIdentifier), pid > 0 else { return }
        _ = WindowManager.createAXElement(for: pid)

        // We can't enumerate AX windows from here without accessibility permission,
        // so instead we hook NSWindow notifications for windows in OUR process,
        // and use a polling approach for other processes via NSWorkspace/CGWindowList.
        // For our own process we use notification observers.
        if app.bundleIdentifier == Bundle.main.bundleIdentifier {
            attachWindowNotifications()
        }
        // External windows are captured via CGWindowList on demand.
    }

    private func attachWindowNotifications() {
        let nc = NotificationCenter.default
        let names: [NSNotification.Name] = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.willCloseNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let win = note.object as? NSWindow else { return }
                    if name == NSWindow.willCloseNotification {
                        self?.windowWillClose(win)
                    } else {
                        self?.windowDidChange(win)
                    }
                }
            }
            windowObservers.append(obs as AnyObject)
        }
    }

    private func windowWillClose(_ window: NSWindow) {
        let processID = ProcessInfo.processInfo.processIdentifier
        let windowNumber = window.windowNumber
        let windowID = windowNumber > 0 ? CGWindowID(exactly: windowNumber) : nil
        noteWindowDestroyed(processID: processID, cgWindowID: windowID, title: window.title)
        scheduleAXEventFlush(delay: 0, urgent: true)
    }

    private func windowDidChange(_ window: NSWindow) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let title = window.title
        let frame = window.frame
        let fp = ScreenFingerprint.current()
        let screenKey = fp.key
        
        // Find which screen this window is mostly on
        let midPoint = CGPoint(x: frame.midX, y: frame.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(midPoint) } ?? NSScreen.screens.first { $0.frame.intersects(frame) }
        let screenName = screen?.localizedName ?? "Unknown Screen"
        let appName = ProcessInfo.processInfo.processName

        let wid = WindowID(appBundleID: bundleID, appName: appName, windowTitle: title, appWindowIndex: 0)
        let record = WindowRecord(
            windowID: wid,
            globalFrame: frame,
            screenKey: screenKey,
            screenFrame: screen?.frame,
            screenName: screenName,
            savedAt: Date()
        )

        pendingSaves[wid] = record

        // Debounce flush
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            self?.flushPendingSaves()
        }
    }

    /// Terminate, sleep and log-out. Writes whatever the coalescing interval
    /// is still holding.
    @objc private func flushAutoSave() {
        autoSaveStore?.flush()
    }

    // MARK: - Auto layout

    /// True when an auto capture for the display setup in front of the user
    /// exists. Restore is offered only then: the frames are absolute, so
    /// applying a different arrangement would put windows where nothing is.
    var autoLayoutMatchesCurrentScreens: Bool {
        autoSaveStore?.entry(forScreenKey: currentFingerprint.key) != nil
    }

    /// The newest auto capture for the display setup in front of the user, when
    /// there is one. Display configurations are retained independently, so a
    /// newer capture on another monitor setup does not hide this one.
    var autoLayoutSnapshot: LayoutSnapshot? {
        autoSaveStore?.entry(forScreenKey: currentFingerprint.key).flatMap { snapshot(from: $0) }
    }

    /// One ring entry as a snapshot, when it was taken on the display setup in
    /// front of the user now.
    func snapshot(from entry: AutoSaveEntry) -> LayoutSnapshot? {
        guard entry.screenKey == currentFingerprint.key else { return nil }
        return LayoutSnapshot(
            id: entry.id,
            name: entry.readableScreenKey ?? currentFingerprint.readableName,
            screenKey: entry.screenKey,
            readableScreenKey: entry.readableScreenKey,
            records: entry.records,
            createdAt: entry.capturedAt,
            updatedAt: entry.capturedAt,
            location: nil,
            isAutoSave: true,
            foregroundBundleID: autoSaveStore?.foregroundApp(forScreenKey: entry.screenKey),
            commandExcludedBundleIDs: []
        )
    }

    /// Where one app's windows were the last time each was seen.
    ///
    /// The ring answers "what did the desk look like at 09:43". This answers
    /// "where was this window", which is the question a relaunching app asks,
    /// and the only one the ring cannot answer once it has rolled past the
    /// capture taken before the app quit.
    ///
    /// Scoped to the display setup in front of the user. A frame from a
    /// two-monitor desk is not an answer on a laptop panel.
    func lastKnownSnapshot(forAppLaunch bundleID: String) -> LayoutSnapshot? {
        guard let store = autoSaveStore else { return nil }
        let key = currentFingerprint.key
        let legacyRecords = store.lastKnown.filter {
            $0.screenKey == key
                && ($0.windowID.appBundleID == bundleID || $0.windowID.appName == bundleID)
        }
        guard let record = store.appWindowDefault(forBundleID: bundleID, screenKey: key)
                ?? legacyRecords.first else { return nil }
        return LayoutSnapshot(
            name: currentFingerprint.readableName,
            screenKey: key,
            readableScreenKey: currentFingerprint.readableName,
            records: [record],
            createdAt: record.savedAt,
            updatedAt: record.savedAt,
            location: nil,
            isAutoSave: true,
            foregroundBundleID: nil,
            commandExcludedBundleIDs: []
        )
    }

    /// What an **automatic** restore should apply.
    ///
    /// Turning the Auto layout on is a statement about what "restore
    /// automatically" ought to mean, so it wins over a saved snapshot here.
    /// Otherwise the app reverts a deliberate change to a checkpoint the user
    /// took at some point in the past, which is what happens today: resize a
    /// window, quit the app, reopen it, and the saved snapshot puts it back.
    ///
    /// Explicit restores are untouched. Choosing a saved session in the UI, or
    /// Full Restore from the menu, still restores exactly what was chosen.
    func automaticRestoreSnapshot(forAppLaunch bundleID: String? = nil)
        -> (snapshot: LayoutSnapshot, isAuto: Bool)? {

        // A snapshot is only an answer for a launching app if it holds a record
        // for that app. Everything else is a candidate that happens to exist.
        func holdsTarget(_ candidate: LayoutSnapshot) -> Bool {
            guard let bundleID else { return true }
            return candidate.records.contains {
                $0.windowID.appBundleID == bundleID || $0.windowID.appName == bundleID
            }
        }

        if store.autoSaveEnabled {
            if let bundleID, let remembered = lastKnownSnapshot(forAppLaunch: bundleID) {
                log("Using the app's saved Auto Layout default for \(bundleID)",
                    level: .verbose, type: .autoSave)
                return (remembered, true)
            }

            // For a newly launching app (bundleID != nil), the newest auto capture
            // (autoLayoutSnapshot) describes the live desktop which may contain the newly opened window at its
            // un-restored default launch coordinates. We must never restore a launching app
            // to its un-restored launch coordinates!
            if bundleID == nil {
                if let auto = autoLayoutSnapshot, holdsTarget(auto) {
                    return (auto, true)
                }
            }
            // The newest capture for the current display is not always the one
            // that has the answer, and it fails in two different ways.
            //
            // For a relaunching app it describes the live desk, and the desk
            // stopped containing that app the moment it quit — measured at 85
            // seconds from quit to the record disappearing.
            //
            // For a display change it describes the configuration just left. Plug
            // a screen back in and the newest capture is the single-display
            // wreckage recorded while it was unplugged, which matches no
            // fingerprint the user is now looking at. `snapshot(from:)` returns
            // nil for an entry taken on another setup, so walking the ring finds
            // the most recent capture that belongs to the screens actually here —
            // which, measured on a reconnect, was sitting two slots back with all
            // 21 windows in the right places.
            var candidates = autoSaveStore?.visibleDisplayEntries ?? []
            let knownIDs = Set(candidates.map(\.id))
            candidates.append(contentsOf: (autoSaveStore?.visibleEntries ?? []).filter {
                !knownIDs.contains($0.id)
            })
            let currentLatestID = autoSaveStore?.entry(forScreenKey: currentFingerprint.key)?.id
            for entry in candidates {
                // For an app launch restore, skip the live latest entry for this screen
                // because it either doesn't have the app or only has its newly launched un-restored state
                if bundleID != nil && entry.id == currentLatestID {
                    continue
                }
                if let earlier = snapshot(from: entry), holdsTarget(earlier) {
                    log("Using an earlier auto capture\(bundleID.map { " for \($0)" } ?? "") — the newest one does not apply",
                        level: .verbose, type: .autoSave)
                    return (earlier, true)
                }
            }
            // The ring has rolled past the capture taken before this app quit,
            // which happens after five captures and no particular amount of
            // time. The per-window memory does not expire.
            if let bundleID, let remembered = lastKnownSnapshot(forAppLaunch: bundleID) {
                log("Using the remembered position for \(bundleID) — \(remembered.records.count) window(s), last seen \(remembered.updatedAt)",
                    level: .verbose, type: .autoSave)
                return (remembered, true)
            }
        }
        if let saved = currentApplicableSnapshot, holdsTarget(saved) {
            return (saved, false)
        }
        return nil
    }

    /// Restores the newest auto capture.
    ///
    /// **Geometry and placement only.** `skipCommandSend: true` keeps it out of
    /// the Command+Shift+R pipeline, which exists for manual snapshots where
    /// the user has chosen a `foregroundBundleID` and per-app exclusions in the
    /// UI. An auto layout has neither, so there is nothing to justify sending
    /// synthetic keystrokes into whatever happens to be focused — it could
    /// refresh a form or toggle reader mode in an unrelated app. The empty
    /// `commandExcludedBundleIDs` below blocks the same path a second time.
    func restoreAutoLayout(entryID: UUID? = nil, showNotification: Bool = true) {
        let chosen = entryID.flatMap { id in autoSaveStore?.visibleEntries.first { $0.id == id } }
            ?? entryID.flatMap { id in autoSaveStore?.visibleDisplayEntries.first { $0.id == id } }
            ?? autoSaveStore?.entry(forScreenKey: currentFingerprint.key)
            ?? autoSaveStore?.latest
        guard let entry = chosen else {
            log("No auto layout recorded yet", level: .moderate, type: .autoSave)
            return
        }
        guard let snapshot = snapshot(from: entry) else {
            log("Auto layout was captured on a different display setup — not restoring",
                level: .moderate, type: .autoSave)
            return
        }

        log("Restoring the auto layout — \(entry.records.count) window(s) captured \(entry.capturedAt)",
            level: .necessary, type: .autoSave)
        restore(snapshot: snapshot,
                showNotification: showNotification,
                skipCommandSend: true)
    }

    private func flushPendingSaves() {
        // The first capture runs off the main actor so the launch window can
        // keep drawing its loading state instead of turning into a beach ball.
        guard isLiveLayoutServerReady || !initialWindowServerCaptureInFlight else { return }

        // If the user is currently focused on a full-screen app space or non-desktop space,
        // do not capture. Accessibility queries on other spaces fail to inspect desktop windows,
        // resulting in distorted or empty window layouts and broken preview cards.
        if isFocusedOnNonDesktopSpace || !WindowSpaces.isCurrentSpaceDesktop() {
            isFocusedOnNonDesktopSpace = true
            log("Skipping auto-save — user is focused on a full-screen / non-desktop space", level: .verbose, type: .autoSave)
            return
        }

        // Do not record a desk that is still moving. Jonathan's call, and a
        // better one than pairing the leftover CG entry with the leftover
        // accessibility frame afterwards: that only ever worked when exactly
        // one window was in flight, while this covers a two-window drag, a
        // restore sweep and a Mission Control animation alike.
        let signature = cgGeometrySignature()
        updateCoordinatedShrinkDetector(with: signature)
        if signature != lastGeometrySignature {
            lastGeometrySignature = signature
            let waitedSince = settleWaitStartedAt ?? Date()
            settleWaitStartedAt = waitedSince
            let waited = Date().timeIntervalSince(waitedSince)
            if waited < Self.settleMaxWait {
                settleRecheckTask?.cancel()
                settleRecheckTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: Self.settleSampleInterval)
                    guard !Task.isCancelled else { return }
                    self?.flushPendingSaves()
                }
                return
            }
            // Giving up on the wait is not a thing to be silent about: the
            // arrangement about to be recorded may well be mid-flight.
            log(String(format: "Geometry still changing after %.1fs — capturing anyway", waited),
                level: .moderate, type: .autoSave)
        }
        // One line per settle, not one per sample: enough to see the gate work
        // without a drag filling the log.
        if let started = settleWaitStartedAt {
            log(String(format: "Desk settled after %.0fms — capturing",
                       Date().timeIntervalSince(started) * 1000),
                level: .verbose, type: .autoSave)
        }
        settleWaitStartedAt = nil
        settleRecheckTask?.cancel()

        pendingSaves.removeAll()
        let fp = ScreenFingerprint.current()
        let currentWindows = captureAllWindows(for: fp, silent: true)
        let newCount = currentWindows.count
        commitCoordinatedShrinkBaseline(using: signature, for: currentWindows)

        if store.autoSaveEnabled
            && !isHandlingDisplayChange
            && !isHandlingSpaceChange
            && !isFocusedOnNonDesktopSpace
            && !isSettlingContestedWindows
            && !isSettlingRestoredLayout
            && !isRestoreInFlight {
            let stableWindows = holdingHeldWindows(currentWindows, screenKey: fp.key)
            if store.usePollingMode {
                reconcilePolledAutoLayoutWindows(with: stableWindows,
                                                 screenKey: fp.key,
                                                 readableScreenKey: fp.readableName)
            } else {
                updateAutoLayoutWindowTracking(with: stableWindows,
                                               screenKey: fp.key,
                                               readableScreenKey: fp.readableName)
            }
        }

        let isInitialServerCapture = !isLiveLayoutServerReady
        if isInitialServerCapture {
            markWindowServerReady()
        }

        // AX can repeatedly notify us about an app that has not actually changed. Publishing
        // the same layout re-renders the full SwiftUI preview (and its springs) every time,
        // preventing App Nap and causing substantial idle energy use.
        let layoutChanged = liveLayoutChanged(from: liveRecords, to: currentWindows)
        if store.usePollingMode && !isRestoreInFlight {
            // Polling uses this map to find the next change. Refresh it only
            // after comparing against `liveRecords`, so a detected move still
            // reaches the shared settled capture and AutoSaveStore. Keep it
            // unchanged during a restore so its final settled geometry remains
            // detectable after the transient movement ends.
            var nextMap: [WindowID: (frame: CGRect, id: UUID)] = [:]
            for record in currentWindows {
                nextMap[record.windowID] = (record.globalFrame, record.id)
            }
            lastKnownWindows = nextMap
        }
        guard layoutChanged else {
            // A noisy AX source becomes almost free at idle: 2, 4, 8, 16, then at most
            // one validation scan every 30 seconds.
            axIdleCaptureInterval = min(axIdleCaptureInterval * 2, 30)
            if isInitialServerCapture {
                triggerLaunchRestoreIfNeeded()
            }
            return
        }
        axIdleCaptureInterval = 2
        // Only advance the live-layout baseline when we are also allowed to record.
        // If a restore is in flight, the windows are still moving: updating the
        // baseline here makes the post-restore flush see no change and silently
        // skip the capture that should record where the windows actually landed.
        if !isRestoreInFlight && !isFocusedOnNonDesktopSpace {
            liveRecords = currentWindows
        }
        log("Live layout updated (\(newCount) windows)", level: .verbose, type: .autoSave)

        if isInitialServerCapture {
            triggerLaunchRestoreIfNeeded()
        }

        // Opt-in, and it writes its own file — a drag never reaches layouts.json.
        // Held off while a display change is being handled, while contested
        // windows are still settling, and for the length of any restore, so the
        // arrangement a restore is about to replace does not become the
        // arrangement it restores to.
        if !store.autoSaveEnabled {
            lastAutoSaveSuppressionReason = nil
        } else if let suppressionReason = currentAutoSaveSuppressionReason() {
            logAutoSaveSuppressionIfNeeded(suppressionReason)
        } else {
            lastAutoSaveSuppressionReason = nil
            autoSaveStore?.record(records: holdingHeldWindows(currentWindows, screenKey: fp.key),
                                  screenKey: fp.key,
                                  readableScreenKey: fp.readableName)
        }
    }

    /// The capture, with every window a restore is still waiting to place left at
    /// the frame the auto layout last recorded for it.
    ///
    /// A held window is one a restore could not reach, because it sits on a Space
    /// the user is not on. Nothing the user does can move it while it is held:
    /// arriving at its Space is the event that releases the hold. So a change to
    /// its frame in the meantime is not an arrangement anyone chose. macOS moves
    /// windows off a display it is disconnecting, and that is what moves them.
    ///
    /// Measured 2026-09-04. One window was held for 143 minutes across two cable
    /// events. Auto-save recorded it wherever macOS had left it, and by the end
    /// every entry in the ring, and the per-window memory that never expires,
    /// agreed on a position nobody had chosen.
    ///
    /// The frame comes from the auto layout's own previous capture, never from
    /// the snapshot the pending restore is going to apply. That restore may be
    /// applying a hand-saved session, and one on this machine holds thirteen
    /// records sharing a single fallback frame. Reading geometry from it here
    /// wrote a two-day-old stacked layout into the auto layout as though it had
    /// been observed, which is how the first version of this fix made things
    /// worse rather than better.
    private func holdingHeldWindows(_ records: [WindowRecord], screenKey: String) -> [WindowRecord] {
        guard let deferred = deferredRestore, !deferred.bundleIDs.isEmpty else { return records }
        // A queue whose snapshot belongs to another display setup is already
        // dead: `retryDeferredRestore` drops it at the next Space change. Those
        // windows are not being held for the desk in front of the user, so
        // nothing should be held back for them.
        guard deferred.snapshot.screenKey == currentFingerprint.key else { return records }
        // The queue is keyed by bundle identifier OR localised name, because that
        // is how records are matched elsewhere in this file.
        func isHeld(_ id: WindowID) -> Bool {
            deferred.bundleIDs.contains(id.appBundleID)
                || (id.appName.map { deferred.bundleIDs.contains($0) } ?? false)
        }
        // The newest capture for this configuration, which is the one this
        // capture is about to replace. Each capture inherits from the last, so a
        // held window's frame stays frozen from the moment the hold began.
        guard let previous = autoSaveStore?.entry(forScreenKey: screenKey)
        else { return records }
        var kept: [WindowID: WindowRecord] = [:]
        for r in previous.records where isHeld(r.windowID) { kept[r.windowID] = r }
        guard !kept.isEmpty else { return records }
        return records.map { live in
            guard var keep = kept[live.windowID] else { return live }
            // The identity and stacking order are the live ones; only the
            // geometry is held back, so nothing downstream sees a new window.
            keep.id = live.id
            keep.zIndex = live.zIndex
            return keep
        }
    }

    /// When a window movement capture detects more than 3 shifted apps, inspects the
    /// authoritative cache (lastKnownWindows) for real movement vs minor jitter.
    /// Reverts jitter on background apps so the capture attributes the real 1 app (up to max 3).
    private func sharpenMovementRecordsAgainstCache(_ records: [WindowRecord], screenKey: String) -> [WindowRecord] {
        guard !lastKnownWindows.isEmpty else { return records }

        // Group candidate moved windows by bundleID
        var deltaByBundle: [String: CGFloat] = [:]
        let realMovementThreshold: CGFloat = 15.0

        for record in records {
            guard let cached = lastKnownWindows[record.windowID] else { continue }
            let posDelta = abs(record.globalFrame.origin.x - cached.frame.origin.x) + abs(record.globalFrame.origin.y - cached.frame.origin.y)
            let dimDelta = abs(record.globalFrame.width - cached.frame.width) + abs(record.globalFrame.height - cached.frame.height)
            let totalDelta = posDelta + dimDelta
            let bundleID = record.windowID.appBundleID

            if totalDelta > 4 {
                deltaByBundle[bundleID] = max(deltaByBundle[bundleID, default: 0], totalDelta)
            }
        }

        // If at most 3 apps moved, no sharpening needed
        guard deltaByBundle.count > 3 else { return records }

        let frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let sortedApps = deltaByBundle.sorted { lhs, rhs in
            let lhsIsFront = (lhs.key == frontmostID)
            let rhsIsFront = (rhs.key == frontmostID)
            if lhsIsFront != rhsIsFront { return lhsIsFront }
            return lhs.value > rhs.value
        }

        // Target: real 1 app; absolute maximum: 3 apps
        let realMoved = sortedApps.filter { $0.value >= realMovementThreshold }
        let allowedBundleIDs: Set<String>
        if realMoved.count == 1 {
            allowedBundleIDs = [realMoved[0].key]
        } else if realMoved.count >= 2 {
            if let first = realMoved.first,
               first.value >= 40,
               first.value >= realMoved[1].value * 2.5,
               first.key == frontmostID {
                allowedBundleIDs = [first.key]
            } else {
                allowedBundleIDs = Set(realMoved.prefix(3).map(\.key))
            }
        } else {
            // If all below 15pt, pick the single highest delta app as the real 1 app
            allowedBundleIDs = [sortedApps[0].key]
        }

        log("auto-save: sharpened movement capture from \(deltaByBundle.count) apps down to \(allowedBundleIDs.count) real app(s) [target 1, max 3]", level: .moderate, type: .autoSave)

        // Revert jitter on background apps to their cached frames
        return records.map { record in
            if allowedBundleIDs.contains(record.windowID.appBundleID) {
                return record
            }
            if let cached = lastKnownWindows[record.windowID] {
                var reverted = record
                reverted.globalFrame = cached.frame
                return reverted
            }
            return record
        }
    }

    /// Compares the display-relevant parts of two captures while tolerating the small coordinate
    /// variations returned by the accessibility APIs between otherwise identical snapshots.
    private func liveLayoutChanged(from previous: [WindowRecord], to current: [WindowRecord]) -> Bool {
        guard previous.count == current.count else { return true }

        // Two-tier comparison:
        // Tier 1: Look up by unique system-level CGWindowID (exact for live windows).
        // Tier 2: Fall back to WindowID (bundle + title + index) for legacy or relaunch records.
        var previousByCGID: [CGWindowID: WindowRecord] = [:]
        for r in previous {
            if let cgid = r.cgWindowID {
                previousByCGID[cgid] = r
            }
        }
        let previousByID = Dictionary(previous.map { ($0.windowID, $0) },
                                      uniquingKeysWith: { first, _ in first })
        for record in current {
            let old: WindowRecord? = {
                if let cgid = record.cgWindowID, let match = previousByCGID[cgid] {
                    return match
                }
                return previousByID[record.windowID]
            }()
            guard let old = old,
                  old.screenKey == record.screenKey,
                  old.screenName == record.screenName,
                  // zIndex (focus/stacking order) is intentionally omitted: space transitions
                  // reshuffle window Z-order without any user layout change, consistent with
                  // AutoSaveStore.recordsMatchGeometry which also ignores zIndex.
                  old.isFullScreenMode == record.isFullScreenMode,
                  old.isNativeFullScreen == record.isNativeFullScreen,
                  framesMatch(old.globalFrame, record.globalFrame) else {
                return true
            }
        }
        return false
    }

    private func framesMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance &&
        abs(lhs.origin.y - rhs.origin.y) <= tolerance &&
        abs(lhs.width - rhs.width) <= tolerance &&
        abs(lhs.height - rhs.height) <= tolerance
    }


    func clearEvents() {
        recentEvents.removeAll()
    }

    /// Removes only `.debug`-type events, preserving restore/save/system history.
    func clearDebugEvents() {
        recentEvents.removeAll { $0.type == .debug }
    }

    // MARK: - Lock State Handlers

    @objc private func screenLockedReceived() {
        _isScreenLockedState = true
        isHandlingScreenUnlock = false
        isOverviewActive = false
        screenUnlockCooldownTask?.cancel()
        screenUnlockCooldownTask = nil
        log("🔒 Screen is locked", level: .verbose, type: .system)
    }

    @objc private func sessionDidResignActive() {
        _isScreenLockedState = true
        isHandlingScreenUnlock = false
        isOverviewActive = false
        screenUnlockCooldownTask?.cancel()
        screenUnlockCooldownTask = nil
    }

    @objc private func screensDidSleep() {
        _isScreenLockedState = true
        isHandlingScreenUnlock = false
        isOverviewActive = false
        screenUnlockCooldownTask?.cancel()
        screenUnlockCooldownTask = nil
    }

    @objc private func screensDidWake() {
        if !isScreenLocked {
            _isScreenLockedState = false
            handleScreenUnlockedIfNeeded()
        }
    }

    @objc private func sessionDidBecomeActive() {
        _isScreenLockedState = false
        handleScreenUnlockedIfNeeded()
    }

    @objc private func screenUnlockedReceived() {
        _isScreenLockedState = false
        log("🔓 Screen unlocked", level: .moderate, type: .system)
        handleScreenUnlockedIfNeeded()
    }

    /// How long the unlock transition is given before windows are touched,
    /// the same allowance the post-unlock settlement below makes.
    private static let unlockSettleNanoseconds: UInt64 = 400_000_000
    /// How often to look again while an earlier restore is still running.
    private static let restoreInFlightPollNanoseconds: UInt64 = 250_000_000

    /// Runs the restore a display change held back while the screen was
    /// locked. One restore, once, with the screen unlocked. If the displays are
    /// still changing, nothing runs here: the change restores when it settles,
    /// and it will find the screen unlocked. Waits for any other restore to
    /// finish first, on the state rather than a clock, because two restores
    /// asserting the same frames is the fight this exists to avoid.
    private func restoreHeldForUnlock() {
        guard let pendingRestore = pendingDisplayRestore else { return }
        if isHandlingDisplayChange || settlingDisplayFingerprint != nil {
            log("🔓 Mac unlocked — the displays are still changing; the layout restores when they settle", level: .moderate, type: .restore)
            return
        }
        autoSaveStore?.discardPendingMovement(reason: "unlock restore pending")
        log("🔓 Mac unlocked — running the restore held back while the screen was locked", level: .moderate, type: .restore)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.unlockSettleNanoseconds)
            while let self, self.isRestoreInFlight, !self.isScreenLocked {
                try? await Task.sleep(nanoseconds: Self.restoreInFlightPollNanoseconds)
            }
            guard let self, !self.isScreenLocked else { return }
            guard self.pendingDisplayRestore?.token == pendingRestore.token else {
                self.log("Skipping superseded display restore held for unlock", level: .moderate, type: .restore)
                return
            }
            guard self.validateDisplayRestore(pendingRestore.token, stage: "unlock") else {
                self.pendingDisplayRestore = nil
                return
            }

            let connectionRequest = pendingRestore.title.map {
                DisplayConnectionRestoreRequest(
                    title: $0,
                    sendsSystemNotification: false,
                    token: pendingRestore.token
                )
            }
            self.pendingDisplayRestore = nil
            self.restoreNow(
                automatic: true,
                displayConnectionRequest: connectionRequest,
                displayRestoreToken: pendingRestore.token
            )
        }
    }

    private func handleScreenUnlockedIfNeeded() {
        isHandlingScreenUnlock = true
        screenUnlockCooldownTask?.cancel()
        screenUnlockCooldownTask = Task { @MainActor [weak self] in
            // Allow 2.0s for displays to wake, WindowServer connections to settle, and wake animations to finish.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.isHandlingScreenUnlock = false
            if self.store.autoSaveEnabled && !self.isScreenLocked && WindowSpaces.isCurrentSpaceDesktop() {
                self.scheduleAXEventFlush(delay: 100_000_000, urgent: true)
            }
        }

        if pendingDisplayRestore != nil {
            // Nothing was restored behind the lock, so there is nothing for the
            // settlement below to settle.
            pendingUnlockAction = nil
            restoreHeldForUnlock()
            return
        }
        guard let pending = pendingUnlockAction else { return }
        pendingUnlockAction = nil

        // The displays can change while the screen is locked: arrive, lock,
        // unplug, unlock. The display change then starts its own restore for
        // the new configuration, and settling the old snapshot as well puts two
        // restores on the same windows at once, the stale one dragging them
        // back toward screens that are no longer there. Measured: an Acer
        // settlement ran three correction sweeps over the Built-in restore that
        // started 0.7s after the unlock. Read the live configuration, not
        // `currentFingerprint`, because an unlock can land while a display
        // change is still settling.
        guard pending.snapshot.screenKey == ScreenFingerprint.current().key else {
            log("🔓 Mac unlocked, but the displays changed since '\(pending.snapshot.name)' was restored — skipping its settlement; the display change restores the current layout", level: .moderate, type: .restore)
            return
        }

        log("🔓 Mac unlocked. Executing post-unlock layout settlement for '\(pending.snapshot.name)'...", level: .moderate, type: .restore)

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // Settle delay: allow WindowServer and Spaces to finish the unlock transition
            try? await Task.sleep(nanoseconds: Self.unlockSettleNanoseconds)

            // 1. 3-pass progressive verification & correction sweep for positions and dimensions
            await self.verifyAndCorrectWindowFrames(for: pending.snapshot)

            // 2. Bring preferred foreground app to front
            if let targetBundleID = pending.snapshot.foregroundBundleID {
                try? await Task.sleep(nanoseconds: 200_000_000)
                self.bringAppToFront(bundleID: targetBundleID)
            }

            // 3. Deliver deferred Notch Notification
            let helloPillEligibility = self.evaluateAndRecordCompletedFullRestoreForWelcomePill(
                layoutID: pending.snapshot.id.uuidString
            )
            self.deliverNotification(
                type: .fullRestore,
                title: lz("Layout Restored"),
                subtitle: self.layoutRestoreNotificationSubtitle(
                    snapshotName: pending.snapshot.name,
                    restoredCount: pending.restoredCount,
                    totalCount: pending.totalCount
                ),
                layoutID: pending.snapshot.id.uuidString,
                displayConnection: pending.displayConnection,
                helloPillSubtitles: self.layoutRestoreWelcomePillSubtitles(
                    snapshotName: pending.snapshot.name,
                    restoredCount: pending.restoredCount,
                    totalCount: pending.totalCount
                ),
                helloPillEligibility: helloPillEligibility
            )

            // 4. Send Command+Shift+R shortcut if enabled
            if pending.shouldSendShortcut {
                self.sendCommandToFrontmostApp(targetBundleID: pending.snapshot.foregroundBundleID, snapshot: pending.snapshot)
            }
        }
    }

    /// Re-verifies all window positions and dimensions against a snapshot and corrects any mismatches (e.g. after screen unlock).
    func verifyAndCorrectWindowFrames(for snapshot: LayoutSnapshot) async {
        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { _, new in new }
        )
        let primaryScreenH = NSScreen.screens.first?.frame.height ?? 0
        let tolerance: CGFloat = 15.0

        func isFrameClose(to target: CGRect, current: CGRect) -> Bool {
            abs(current.origin.x - target.origin.x) <= tolerance &&
            abs(current.origin.y - target.origin.y) <= tolerance &&
            abs(current.size.width - target.size.width) <= tolerance &&
            abs(current.size.height - target.size.height) <= tolerance
        }

        var resolvedTargets: [(record: WindowRecord, element: AXUIElement, targetFrame: CGRect)] = []
        let groupedRecords = Dictionary(grouping: snapshot.records, by: { $0.windowID.appBundleID })

        for (bundleID, appRecords) in groupedRecords {
            guard let app = runningApps.values.first(where: { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID }) else {
                continue
            }
            let appAX = WindowManager.createAXElement(for: app.processIdentifier)
            var windowsValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &windowsValue) == .success,
                  let windowList = windowsValue as? [AXUIElement] else {
                continue
            }

            var unclaimed = windowList
            for rec in appRecords {
                if rec.isNativeFullScreen || rec.isFullScreenMode { continue }
                let target = self.calculateTargetFrame(for: rec)
                let targetSize = rec.globalFrame.size
                let targetAspect = targetSize.width / max(targetSize.height, 1)

                var bestIdx = -1
                var bestDiff = CGFloat.infinity

                for (idx, el) in unclaimed.enumerated() {
                    guard let frame = self.getCurrentFrame(of: el) else { continue }
                    let elAspect = frame.width / max(frame.height, 1)
                    let aspectDiff = abs(elAspect - targetAspect)
                    let targetArea = targetSize.width * targetSize.height
                    let elArea = frame.width * frame.height
                    let areaDiff = abs(elArea - targetArea) / max(targetArea, 1)
                    let score = aspectDiff * 2.0 + areaDiff
                    if score < bestDiff {
                        bestDiff = score
                        bestIdx = idx
                    }
                }

                if bestIdx != -1 {
                    let element = unclaimed.remove(at: bestIdx)
                    resolvedTargets.append((record: rec, element: element, targetFrame: target))
                }
            }
        }

        guard !resolvedTargets.isEmpty else { return }

        // 3 progressive correction sweeps with settle intervals
        for sweepAttempt in 1...3 {
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms settle per sweep
            var mismatches: [(record: WindowRecord, element: AXUIElement, targetFrame: CGRect)] = []

            for resolved in resolvedTargets {
                guard let current = self.getCurrentFrame(of: resolved.element) else { continue }
                let targetFrame = resolved.targetFrame
                let axTargetFrame = CGRect(
                    x: targetFrame.origin.x,
                    y: primaryScreenH - targetFrame.origin.y - targetFrame.height,
                    width: targetFrame.width,
                    height: targetFrame.height
                )
                if !isFrameClose(to: axTargetFrame, current: current) {
                    mismatches.append(resolved)
                }
            }

            if mismatches.isEmpty {
                self.log("✅ Post-unlock window frame verification verified all \(resolvedTargets.count) windows in position.", level: .verbose, type: .restore)
                break
            }

            self.log("⚠️ Post-unlock verification sweep \(sweepAttempt)/3 found \(mismatches.count) mismatched window(s). Correcting...", level: .moderate, type: .restore)
            for resolved in mismatches {
                let targetFrame = resolved.targetFrame
                let axX = targetFrame.origin.x
                let axY = primaryScreenH - targetFrame.origin.y - targetFrame.height
                let axW = targetFrame.width
                let axH = targetFrame.height

                var pos = CGPoint(x: axX, y: axY)
                var sz = CGSize(width: axW, height: axH)

                if let v = AXValueCreate(.cgPoint, &pos) {
                    _ = AXUIElementSetAttributeValue(resolved.element, kAXPositionAttribute as CFString, v)
                }
                if let v = AXValueCreate(.cgSize, &sz) {
                    _ = AXUIElementSetAttributeValue(resolved.element, kAXSizeAttribute as CFString, v)
                }
                if let v = AXValueCreate(.cgPoint, &pos) {
                    _ = AXUIElementSetAttributeValue(resolved.element, kAXPositionAttribute as CFString, v)
                }
            }
        }
    }

    // MARK: - Screen Change
    
    private var screenChangeTask: Task<Void, Never>?
    private var pendingConnectedNames: Set<String> = []

    /// Suppresses auto-save while a display change is being handled, and a
    /// counter so a superseded task can tell whether the hold is still its own
    /// to release.
    private var isHandlingDisplayChange = false
    private var isHandlingSpaceChange = false
    private var isFocusedOnNonDesktopSpace = false
    /// Set to true when a display-removal wipe was skipped because the user was
    /// on a non-desktop Space. Flushed the moment we return to the desktop.
    private var pendingCacheWipe = false
    private var pendingAppLaunchesOnOtherSpaces: Set<String> = []
    private var hasPendingMovementWaitingForDesktop = false
    private var pendingMovementScreenKey: String?
    private var spaceChangeCooldownTask: Task<Void, Never>?
    private var isSettlingRestoredLayout = false
    private var restoreSettlingTask: Task<Void, Never>?
    private var displayChangeGeneration = 0
    private var pendingAppLaunchRestores = 0
    private var appLaunchRestoreBlueSuppressionUntil: Date = .distantPast
    private var lastAutoSaveSuppressionReason: String?
    private var lastAutoSaveSuppressionLogAt: Date = .distantPast

    private var isAnyRestoreEngineActive: Bool {
        isRestoreInFlight
            || isSettlingRestoredLayout
            || isSettlingContestedWindows
            || isHandlingDisplayChange
            || isHandlingScreenUnlock
            || pendingDisplayRestore != nil
            || pendingAppLaunchRestores > 0
    }

    private func currentAutoSaveSuppressionReason() -> String? {
        if isHandlingDisplayChange { return "display change in progress" }
        if isHandlingSpaceChange { return "space change in progress" }
        if isHandlingScreenUnlock { return "screen unlock settling" }
        if isScreenLocked { return "screen locked" }
        if isFocusedOnNonDesktopSpace || !WindowSpaces.isCurrentSpaceDesktop() { return "non-desktop space active" }
        if isSettlingContestedWindows { return "settling contested windows" }
        if isSettlingRestoredLayout { return "settling restored layout" }
        if isRestoreInFlight { return "restore in flight" }
        if pendingDisplayRestore != nil { return "display restore held for unlock" }
        if pendingAppLaunchRestores > 0 { return "app launch restore pending" }
        if isOverviewActive { return "system overview active (Mission Control / Exposé / Show Desktop)" }
        if coordinatedShrinkDetector.isActive { return "coordinated window shrink detected" }
        return nil
    }

    private func logAutoSaveSuppressionIfNeeded(_ reason: String, now: Date = Date()) {
        let shouldLog = reason != lastAutoSaveSuppressionReason
            || now.timeIntervalSince(lastAutoSaveSuppressionLogAt) >= 30
        guard shouldLog else { return }
        lastAutoSaveSuppressionReason = reason
        lastAutoSaveSuppressionLogAt = now
        log("Skipping auto-save — \(reason)", level: .moderate, type: .autoSave)
    }

    /// True while contested windows are still being re-applied.
    ///
    /// Nothing should record the desk while this is set: it is not an
    /// arrangement, it is a disagreement between the layout and an app, and
    /// whichever frame happens to be in place when a capture lands would become
    /// the thing the next restore reproduces.
    private(set) var isSettlingContestedWindows = false

    /// Gaps between late correction attempts, in nanoseconds.
    ///
    /// Backoff rather than a single guess: the contest with an app's own frame
    /// restoration was measured lasting past six seconds and finished well
    /// inside a minute, and the exact duration is not knowable in advance.
    /// Stops as soon as a window takes the frame, so the later entries only
    /// cost anything in the cases that need them.
    private static let lateCorrectionDelays: [UInt64] = [
        3_000_000_000, 5_000_000_000, 8_000_000_000, 15_000_000_000, 30_000_000_000,
    ]

    /// Position and size of a window, as the accessibility API reports it.
    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let p = axValue(posRef), let sz = axValue(sizeRef) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p, .cgPoint, &origin),
              AXValueGetValue(sz, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Send a window to another display and bring it straight back.
    ///
    /// An app that is re-asserting its own remembered frame stops the instant
    /// its window changes display. Measured 2026-09-03: a window that had
    /// refused 1280x720 through twenty-one correction passes, a six second
    /// retry and a sixty second backoff accepted it immediately after a trip to
    /// the other screen and back, and held it.
    ///
    /// Why it works is not established — only that it does, every time it was
    /// tried. It is a last resort, used once a window has already refused a
    /// plain re-apply, because it is the only visible thing RMW does: the
    /// window appears elsewhere for a moment before landing where it belongs.
    private static func nudgeViaAnotherDisplay(_ element: AXUIElement,
                                               target: CGRect,
                                               primaryScreenH: CGFloat) async {
        let centre = CGPoint(x: target.midX, y: target.midY)
        // Any screen that is not the one the window is heading for.
        guard let elsewhere = NSScreen.screens.first(where: { !$0.frame.contains(centre) })
                ?? NSScreen.screens.first else { return }

        let parking = elsewhere.visibleFrame
        var size = CGSize(width: min(target.width, parking.width),
                          height: min(target.height, parking.height))
        var away = CGPoint(x: parking.minX,
                           y: primaryScreenH - parking.maxY)
        if let p = AXValueCreate(.cgPoint, &away) {
            _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, p)
        }
        if let sz = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sz)
        }

        // Long enough for the window server to register the change of display,
        // short enough to read as a flicker rather than a journey.
        try? await Task.sleep(nanoseconds: nudgeDwell)

        var home = CGPoint(x: target.origin.x,
                           y: primaryScreenH - target.origin.y - target.height)
        var full = target.size
        if let p = AXValueCreate(.cgPoint, &home) {
            _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, p)
        }
        if let sz = AXValueCreate(.cgSize, &full) {
            _ = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sz)
        }
        if let p = AXValueCreate(.cgPoint, &home) {
            _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, p)
        }
    }

    /// How long the window rests on the other display before coming back.
    private static let nudgeDwell: UInt64 = 120_000_000

    /// Close enough that nobody could see the difference.
    private static let frameEpsilon: CGFloat = 4

    private static func framesAgree(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.origin.x - b.origin.x) <= frameEpsilon
            && abs(a.origin.y - b.origin.y) <= frameEpsilon
            && abs(a.width - b.width) <= frameEpsilon
            && abs(a.height - b.height) <= frameEpsilon
    }

    /// The configuration a settle task is waiting on, and the task itself.
    private var settlingDisplayFingerprint: ScreenFingerprint?
    private var displaySettleTask: Task<Void, Never>?

    /// How long the screen list must hold still before it is acted on.
    ///
    /// Attaching or removing a display is not one event. Measured on a Mac with
    /// an external display attached the whole time:
    ///
    ///     16:51:54.577  Built-in (1 screen)
    ///     16:51:55.127  Built-in + virtual display (2 screens)
    ///     16:51:55.740  Built-in (1 screen)
    ///     16:51:56.344  Built-in + virtual display (2 screens)
    ///     16:51:57.430  restore fires on that last one
    ///
    /// The external display is in none of them. Acting on a reading taken
    /// mid-flap restored a single-display layout over a two-display desk and
    /// dragged the user's windows off the external screen.
    private static let displaySettleInterval: UInt64 = 2_000_000_000
    /// Suppresses auto-save for the length of a restore. `isHandlingDisplayChange`
    /// covers the restore a display change asks for; this covers every other one,
    /// including the full restore RememberMyWindows performs at launch. A count
    /// rather than a flag, so a single-app restore finishing does not release the
    /// hold a full restore is still relying on.
    private var restoresInFlight = 0
    private var isRestoreInFlight: Bool { restoresInFlight > 0 }

    /// True while Mission Control, App Exposé, or Show Desktop is in progress.
    private(set) var isOverviewActive: Bool = false


    @objc private func overviewDidBegin() {
        guard !isOverviewActive else { return }
        isOverviewActive = true
        log("System overview active (Mission Control / Exposé / Show Desktop) — suppressing auto-layout captures", level: .moderate, type: .autoSave)
    }

    @objc private func overviewDidEnd() {
        coordinatedShrinkDetector.noteOverviewEnded()
        guard isOverviewActive else { return }
        isOverviewActive = false
        log("System overview ended", level: .moderate, type: .autoSave)
    }


    private func validateDisplayRestore(_ token: DisplayRestoreToken, stage: String) -> Bool {
        let liveScreenKey = ScreenFingerprint.current().key
        let isCurrent = displayChangeGeneration == token.generation
            && settlingDisplayFingerprint == nil
            && currentFingerprint.key == token.screenKey
            && liveScreenKey == token.screenKey
        guard !isCurrent else { return true }

        log(
            "Skipping stale display restore at \(stage): expected key \(token.screenKey), active key \(currentFingerprint.key), live key \(liveScreenKey), generation \(token.generation)/\(displayChangeGeneration), settling=\(settlingDisplayFingerprint != nil).",
            level: .moderate,
            type: .restore
        )
        return false
    }

    @objc private func screensChanged() {
        let newFP = ScreenFingerprint.current()

        if currentFingerprint == newFP && settlingDisplayFingerprint == nil {
            log("🖥️ Display parameters changed (e.g. transparency), but physical configuration is identical. Ignoring.", level: .verbose, type: .system)
            return
        }

        // Raised here, not in the settled half. The gap between the two is a
        // window where the fingerprint has already become the arriving
        // configuration while the windows are still where the departing one
        // left them, and a capture landing there overwrites the layout the
        // restore is about to apply.
        if settlingDisplayFingerprint == nil {
            if isAnyRestoreEngineActive {
                autoSaveStore?.discardPendingMovement(reason: "display change during active restore")
            } else {
                // Not deferred to the settle: flush the arrangement made before
                // the display change began before raising `isHandlingDisplayChange`.
                autoSaveStore?.flush()
            }
            isHandlingDisplayChange = true
            isOverviewActive = false
            invalidateCoordinatedShrinkBaseline()
            displayChangeGeneration += 1
            screenChangeTask?.cancel()
            screenChangeTask = nil
            if pendingDisplayRestore != nil {
                log("Discarding the pending display restore because a new display change began", level: .moderate, type: .restore)
                pendingDisplayRestore = nil
            }
            autoSaveStore?.flush()
        }

        settlingDisplayFingerprint = newFP
        log("🖥️ Display config changing → \(newFP.readableName) (\(newFP.displays.count) screen(s)) — waiting for it to settle",
            level: .verbose, type: .system)

        displaySettleTask?.cancel()
        displaySettleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.displaySettleInterval)
            guard !Task.isCancelled, let self else { return }
            self.settlingDisplayFingerprint = nil
            self.handleSettledDisplayChange()
        }
    }

    private func handleSettledDisplayChange() {
        let oldFP = currentFingerprint
        let newFP = ScreenFingerprint.current()
        let newKey = newFP.key
        currentFingerprint = newFP

        if oldFP == newFP {
            log("🖥️ Display configuration settled back to \(newFP.readableName) — nothing to do",
                level: .verbose, type: .system)
            isHandlingDisplayChange = false
            return
        }

        log("🖥️ Display config changed → \(newFP.readableName) (\(newFP.displays.count) screen(s))", level: .moderate, type: .system)

        // Reset the baseline of running applications for this screen session so
        // future launches on this screen are recognized.
        startupBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))

        // Write whatever is still coalescing before anything else touches the
        // desk. `pending` carries the OUTGOING configuration's key, so this
        // preserves the arrangement under the configuration it was made in.
        // Without it, up to one coalescing interval of the user's work is lost
        // at exactly the moment it matters: measured, an arrangement finished
        // eighteen seconds before an unplug was never written, and the reconnect
        // faithfully restored a snapshot that predated half of it. The trailing
        // flush cannot cover this — it aims at `lastWrite + interval`, and a
        // display change arrives first.
        //
        // Done by `screensChanged` on the first notification, because by the
        // time this runs the settle has already elapsed.

        let hasSavedSession = store.snapshots.values.contains { $0.screenKey == newKey && !$0.isAutoSave }
        // Auto captures count too. This gate predates the auto layout and asked
        // only whether a snapshot had been saved BY HAND for the configuration
        // being arrived at, so plugging in a display nobody had thought to press
        // Save on skipped the restore entirely — no attempt, no log line. On a
        // desk where auto-save is doing the remembering, that is every display.
        let hasAutoCapture = store.autoSaveEnabled
            && (autoSaveStore?.entry(forScreenKey: newKey) != nil)

        // Detect added / removed displays using stable display UUIDs as well as display count
        let oldDisplayIDs = Set(oldFP.displays.map { $0.uuid ?? "\($0.screenNumber)" })
        let newDisplayIDs = Set(newFP.displays.map { $0.uuid ?? "\($0.screenNumber)" })
        let addedDisplayIDs   = newDisplayIDs.subtracting(oldDisplayIDs)
        let removedDisplayIDs = oldDisplayIDs.subtracting(newDisplayIDs)

        if !removedDisplayIDs.isEmpty || newFP.displays.count < oldFP.displays.count {
            // Display removal invalidates all cached AX frames — positions shift unpredictably.
            // Guard: if the user is currently on a non-desktop Space (e.g. full-screen app),
            // AX reports virtual/garbage coordinates for all windows. Wiping and immediately
            // refilling the cache from that state would poison it with wrong positions.
            // Defer the wipe until we return to the desktop Space instead.
            if isFocusedOnNonDesktopSpace {
                log("⚠️ Display removed while on non-desktop Space — deferring AX cache wipe until desktop returns", level: .moderate, type: .system)
                pendingCacheWipe = true
            } else {
                log("⚠️ Display removed — clearing AX cache to prevent ghost windows", level: .moderate, type: .system)
                cachedAXWindowsByPID.removeAll()
                lastCGWindowsByPID.removeAll()
            }
        }

        let connectedScreenNames: [String] = {
            let fromAddedIDs = newFP.displays.filter { addedDisplayIDs.contains($0.uuid ?? "\($0.screenNumber)") }.compactMap { $0.name }
            if !fromAddedIDs.isEmpty { return fromAddedIDs }
            return NSScreen.screens.compactMap { $0.localizedName }
        }()
        
        for name in connectedScreenNames {
            if name != "Unknown Screen" && !name.isEmpty {
                pendingConnectedNames.insert(name)
            }
        }
        
        // Even if we don't know the name yet, remember that a screen was added
        let hasAnyAddedScreens = !addedDisplayIDs.isEmpty || newFP.displays.count > oldFP.displays.count
        if !hasAnyAddedScreens {
            pendingConnectedNames.removeAll()
        }

        // Detect if we reverted to only the built-in laptop screen
        let isRevertingToBuiltInOnly = (!removedDisplayIDs.isEmpty || newFP.displays.count < oldFP.displays.count) && newFP.displays.count == 1
        let disconnectedScreenNames = oldFP.displays.filter { removedDisplayIDs.contains($0.uuid ?? "\($0.screenNumber)") }.compactMap { $0.name }
            .filter { !$0.isEmpty && $0 != "Unknown Screen" }

        let displayDisconnectionTitle: String? = {
            guard isRevertingToBuiltInOnly else { return nil }
            let names = disconnectedScreenNames.sorted()
            let unpluggedTitle = lz("Unplugged")
            guard !names.isEmpty else { return unpluggedTitle }
            return "\(names.joined(separator: " & ")) \(unpluggedTitle)"
        }()

        // This is scoped to an added display or a disconnection reverting to built-in.
        let displayConnectionTitle: String? = {
            guard hasAnyAddedScreens else { return nil }
            let names = pendingConnectedNames.sorted()
            guard !names.isEmpty else { return "Display Connected" }
            return "\(names.joined(separator: " & ")) Connected"
        }()
        let displayEventTitle = displayConnectionTitle ?? displayDisconnectionTitle
        let displayChangeTitle = displayEventTitle ?? "Display Configuration Changed"

        // Nothing below starts a restore unless the branch just after this does,
        // so release the hold on every other path or auto-save stays switched
        // off for the rest of the session.
        // Anything that does not start a restore must release the hold, or
        // auto-save stays switched off for the rest of the session.
        var willRestore = false
        defer {
            if !willRestore { isHandlingDisplayChange = false }
        }

        // The hold is already up: `screensChanged` raises it on the first
        // notification, which is earlier than here by the length of the settle.
        if store.autoRestoreEnabled && (hasSavedSession || hasAutoCapture) {
            willRestore = true
            screenChangeTask?.cancel()
            let generation = displayChangeGeneration
            let restoreToken = DisplayRestoreToken(screenKey: newKey, generation: generation)
            screenChangeTask = Task { @MainActor [weak self] in
                // Released by whichever task owns the current generation, so a
                // superseded one cannot clear a newer one's hold. Installed
                // before the cancellation check: display changes arrive in
                // bursts, and a cancelled task that skipped this would leave
                // auto-save switched off for the rest of the session.
                defer {
                    if let self, self.displayChangeGeneration == generation {
                        self.isHandlingDisplayChange = false
                    }
                }
                // Wait 1.0 second for the display connection storm to settle
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self = self else { return }
                guard self.validateDisplayRestore(restoreToken, stage: "before automatic restore") else { return }

                // Hold the restore until unlock rather than run it behind the
                // lock, where positions do not stick. See
                // `pendingDisplayRestore`.
                if self.isScreenLocked {
                    self.log("🔒 Screen is locked — holding the restore until unlock; window positions set behind the lock do not stick", level: .necessary, type: .restore)
                    self.pendingDisplayRestore = PendingDisplayRestore(
                        token: restoreToken,
                        title: displayEventTitle
                    )
                    self.pendingConnectedNames.removeAll()
                    return
                }

                // For added or disconnected displays, restore selection decides whether this
                // is the connection/disconnection alert or the first Welcome
                // subtitle.
                if let displayEventTitle {
                    self.restoreNow(
                        automatic: true,
                        displayConnectionRequest: DisplayConnectionRestoreRequest(
                            title: displayEventTitle,
                            sendsSystemNotification: true,
                            token: restoreToken
                        ),
                        displayRestoreToken: restoreToken
                    )
                } else {
                    if !self.store.welcomeNotchPillEnabled {
                        self.deliverNotification(
                            type: .displayChange,
                            title: displayChangeTitle,
                            subtitle: "Restoring layout..."
                        )
                    }
                    self.restoreNow(
                        automatic: true,
                        displayConnectionRequest: nil,
                        displayRestoreToken: restoreToken
                    )
                }
                
                // Clear the pending names
                self.pendingConnectedNames.removeAll()

                // Wait for the restore to place and settle windows, then record the clean restored layout
                // as the display event row. This sets the neat restored arrangement as its baseline so any
                // subsequent user window move compares cleanly against it.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled,
                      self.validateDisplayRestore(restoreToken, stage: "before post-restore capture") else { return }

                let settledWindows = self.captureAllWindows(for: newFP, silent: true)
                let stableWindows = self.holdingHeldWindows(settledWindows, screenKey: newFP.key)
                self.autoSaveStore?.record(
                    records: stableWindows,
                    screenKey: newFP.key,
                    readableScreenKey: newFP.readableName,
                    force: true,
                    isDisplayConnection: hasAnyAddedScreens,
                    isDisplayDisconnection: isRevertingToBuiltInOnly
                )
            }
        } else if hasAnyAddedScreens || isRevertingToBuiltInOnly {
            // When auto-restore is not enabled or no saved layout exists, hold off auto-save
            // for the connection settle period, then record the settled layout as a display event row.
            willRestore = true
            screenChangeTask?.cancel()
            let generation = displayChangeGeneration
            let restoreToken = DisplayRestoreToken(screenKey: newKey, generation: generation)
            screenChangeTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.displayChangeGeneration == generation {
                        self.isHandlingDisplayChange = false
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self = self else { return }
                guard self.validateDisplayRestore(restoreToken, stage: "before display event capture") else { return }
                let settledWindows = self.captureAllWindows(for: newFP, silent: true)
                let stableWindows = self.holdingHeldWindows(settledWindows, screenKey: newFP.key)
                self.autoSaveStore?.record(
                    records: stableWindows,
                    screenKey: newFP.key,
                    readableScreenKey: newFP.readableName,
                    force: true,
                    isDisplayConnection: hasAnyAddedScreens,
                    isDisplayDisconnection: isRevertingToBuiltInOnly
                )
            }
        }
    }

    // MARK: - Notification Delivery (Notch & macOS System Notifications)

    enum NotificationEventType {
        case fullRestore
        case singleRestore
        case displayChange
        case snapshotUpdate
        case desktopToggle
        case permissionWarning
    }

    private var notchWindow: NotchNotificationWindow?
    private var welcomeNotchWindow: NotchWelcomeWindow?
    private var isFirstRestoreSinceLaunch: Bool = true
    private static let welcomePillRestoreHistoryKey = "welcomePillRecentFullRestoreLayoutIDs"
    private static let welcomePillCooldown: TimeInterval = 8 * 60 * 60

    /// Returns whether an eligible full restore should show the Hello pill.
    /// It shows on the first eligible restore after launch, when the layout is
    /// absent from the two most recent completed restores, or after eight hours.
    func evaluateWelcomeNotchPill(for layoutKey: String?) -> Bool {
        guard store.welcomeNotchPillEnabled,
              let layoutKey,
              !layoutKey.isEmpty else { return false }

        let recentLayoutIDs = UserDefaults.standard.stringArray(forKey: Self.welcomePillRestoreHistoryKey) ?? []
        let lastDate = UserDefaults.standard.object(forKey: "lastWelcomeNotchDate") as? Date

        // 1. First eligible restore after app launch.
        if isFirstRestoreSinceLaunch {
            return true
        }

        // 2. The restored layout is different from each of the two most recent
        // completed full restores. Repeated IDs remain separate restore events.
        if !recentLayoutIDs.contains(layoutKey) {
            return true
        }

        // 3. Eight hours have elapsed since the last pill.
        guard let lastDate else { return true }
        return Date().timeIntervalSince(lastDate) >= Self.welcomePillCooldown
    }

    /// Evaluates against prior restores, then records this completed restore.
    /// Call once per completed full restore, regardless of notification settings.
    private func evaluateAndRecordCompletedFullRestoreForWelcomePill(layoutID: String) -> Bool {
        guard !layoutID.isEmpty else { return false }

        let shouldShowPill = evaluateWelcomeNotchPill(for: layoutID)
        let defaults = UserDefaults.standard
        var recentLayoutIDs = defaults.stringArray(forKey: Self.welcomePillRestoreHistoryKey) ?? []
        recentLayoutIDs.append(layoutID)
        defaults.set(Array(recentLayoutIDs.suffix(2)), forKey: Self.welcomePillRestoreHistoryKey)
        return shouldShowPill
    }

    /// Directly presents the Apple-style glass Hello notch notification pill.
    func showWelcomeNotchPillDirect(
        subtitle: String,
        subsequentSubtitles: [String] = [],
        playSound: Bool = true
    ) {
        let present = { [weak self] in
            guard let self = self else { return }
            self.notchWindow?.dismiss()
            self.welcomeNotchWindow?.dismiss()
            let welcomeWin = NotchWelcomeWindow(
                subtitle: subtitle,
                subsequentSubtitles: subsequentSubtitles
            )
            welcomeWin.isScreenLocked = self.isScreenLocked
            if self.store.coexistWithVorssaintNotch {
                welcomeWin.onDismissCompleted = {
                    VorssaintNotchCoordinator.shared.didDismissPill()
                }
            }
            self.welcomeNotchWindow = welcomeWin
            welcomeWin.show(subtitle: subtitle)

            let masterSoundEnabled = UserDefaults.standard.object(forKey: "masterSoundEnabled") as? Bool ?? true
            if playSound && self.store.welcomeNotchPillSoundEnabled && masterSoundEnabled {
                SystemSound.playSound(named: self.store.welcomeNotchPillSoundName, volume: self.effectiveNotchSoundVolume)
            }
        }

        if self.store.coexistWithVorssaintNotch {
            VorssaintNotchCoordinator.shared.prepareForPill(completion: present)
        } else {
            present()
        }
    }

    /// Settings hover-preview using the same subtitle sequence as a completed full restore.
    func previewWelcomeNotchPill() {
        let subtitles = layoutRestoreWelcomePillSubtitles(
            snapshotName: lz("Home"),
            restoredCount: 6,
            totalCount: 6
        )
        guard let firstSubtitle = subtitles.first else { return }

        showWelcomeNotchPillDirect(
            subtitle: firstSubtitle,
            subsequentSubtitles: Array(subtitles.dropFirst()),
            playSound: true
        )
    }

    @objc private func handleTestWelcomeNotchNotification(_ notification: Notification) {
        let testSubtitle = (notification.userInfo?["subtitle"] as? String) ?? "Home · 6/6 windows"

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.showWelcomeNotchPillDirect(subtitle: testSubtitle)
        }
    }

    private func layoutRestoreNotificationSubtitle(
        snapshotName: String,
        restoredCount: Int,
        totalCount: Int,
        deferredCount: Int = 0
    ) -> String {
        // Hebrew starts with a Hebrew phrase to establish RTL paragraph direction.
        // Isolates keep the mixed-script monitor name and numeric counts in order.
        let isolatedSnapshotName = "\u{2068}\(snapshotName)\u{2069}"
        let isolatedRestoredCount = "\u{2066}\(restoredCount)\u{2069}"
        let isolatedTotalCount = "\u{2066}\(totalCount)\u{2069}"
        var subtitle = String(
            format: lz("%@ · %@/%@ windows"),
            isolatedSnapshotName,
            isolatedRestoredCount,
            isolatedTotalCount
        )

        if deferredCount > 0 {
            let isolatedDeferredCount = "\u{2066}\(deferredCount)\u{2069}"
            subtitle += " · \(isolatedDeferredCount) \(lz("waiting for their Space"))"
        }

        return subtitle
    }

    /// Queues the saved layout identity separately from the full restore result.
    private func layoutRestoreWelcomePillSubtitles(
        snapshotName: String,
        restoredCount: Int,
        totalCount: Int,
        deferredCount: Int = 0
    ) -> [String] {
        let isolatedRestoredCount = "\u{2066}\(restoredCount)\u{2069}"
        let isolatedTotalCount = "\u{2066}\(totalCount)\u{2069}"
        var resultSubtitle = String(
            format: lz("%@/%@ windows"),
            isolatedRestoredCount,
            isolatedTotalCount
        )

        if deferredCount > 0 {
            let isolatedDeferredCount = "\u{2066}\(deferredCount)\u{2069}"
            resultSubtitle += " · \(isolatedDeferredCount) \(lz("waiting for their Space"))"
        }

        return [snapshotName, resultSubtitle]
    }

    /// Splits the already-localized auto-restore subtitle without changing its copy.
    private func autoRestoreWelcomePillSubtitles(from subtitle: String) -> [String] {
        let components = subtitle.components(separatedBy: " · ")
        guard components.count > 1 else { return [subtitle] }
        return [components[0], components.dropFirst().joined(separator: " · ")]
    }


    func showNotchNotificationPublic(title: String, subtitle: String, isCompact: Bool = false, bundleID: String? = nil, appIcon: NSImage? = nil, triggerKey: String? = nil) {
        deliverNotification(type: .singleRestore, title: title, subtitle: subtitle, isCompact: isCompact, bundleID: bundleID, appIcon: appIcon, triggerKey: triggerKey)
    }

    /// Settings hover-preview: fires only the specified channel with realistic notification text and icons.
    func previewChannelNotification(channel: NotificationChannel, eventType: NotificationEventType) {
        let (title, subtitle, isCompact, bundleID): (String, String, Bool, String?) = {
            switch eventType {
            case .fullRestore:
                if self.store.autoSaveEnabled {
                    let count = 5
                    let format = lz("Captured %@ · %d/%d windows")
                    let timeText = String(format: lz("%@ ago"), "5m")
                    return (lz("Auto Layout Restored"), String(format: format, timeText, count, count), false, nil)
                } else {
                    let snapName = self.store.snapshots.values.first?.name ?? lz("Home")
                    let count = self.store.snapshots.values.first?.records.count ?? 5
                    let subtitle = self.layoutRestoreNotificationSubtitle(
                        snapshotName: snapName,
                        restoredCount: count,
                        totalCount: count
                    )
                    return (lz("Layout Restored"), subtitle, false, nil)
                }
            case .singleRestore:
                return ("Safari \(lz("Restored"))", "", true, "com.apple.Safari")
            case .displayChange:
                return (lz("Display Connected"), lz("Restoring layout..."), false, nil)
            case .snapshotUpdate:
                let snapName = self.store.snapshots.values.first?.name ?? lz("Home")
                return ("Safari \(lz("Saved"))", snapName, true, "com.apple.Safari")
            case .desktopToggle:
                return (lz("Desktop Clean"), lz("All windows hidden"), true, "com.apple.finder")
            case .permissionWarning:
                return ("RememberMyWindows", lz("Permission required"), false, nil)
            }
        }()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let masterSoundEnabled = UserDefaults.standard.object(forKey: "masterSoundEnabled") as? Bool ?? true
            if channel == .notch {
                // Force notch only — bypass showSystemNotification check
                guard !self.isScreenLocked else { return }
                let presentPreview = { [weak self] in
                    guard let self = self else { return }
                    self.notchWindow?.dismiss()
                    let window = NotchNotificationWindow(title: title, subtitle: subtitle, isCompact: isCompact, bundleID: bundleID, appIcon: nil)
                    if self.store.coexistWithVorssaintNotch {
                        window.onDismissCompleted = {
                            VorssaintNotchCoordinator.shared.didDismissPill()
                        }
                    }
                    self.notchWindow = window
                    window.show()
                }
                if self.store.coexistWithVorssaintNotch {
                    VorssaintNotchCoordinator.shared.prepareForPill(completion: presentPreview)
                } else {
                    presentPreview()
                }
                // Also play the correct per-event sound for the notch channel
                let soundEnabled: Bool
                let soundName: String
                switch eventType {
                case .fullRestore:
                    soundEnabled = self.store.notchSoundOnFullRestore
                    soundName = self.store.notchSoundNameFullRestore
                case .singleRestore:
                    soundEnabled = self.store.notchSoundOnSingleRestore
                    soundName = self.store.notchSoundNameSingleRestore
                case .displayChange:
                    soundEnabled = self.store.notchSoundOnDisplayChange
                    soundName = self.store.notchSoundNameDisplayChange
                case .snapshotUpdate:
                    soundEnabled = self.store.notchSoundOnSnapshotUpdate
                    soundName = self.store.notchSoundNameSnapshotUpdate
                case .desktopToggle:
                    soundEnabled = self.store.notchSoundOnDesktopToggle
                    soundName = self.store.notchSoundNameDesktopToggle
                case .permissionWarning:
                    soundEnabled = true
                    soundName = self.store.defaultNotificationSound
                }
                if soundEnabled && masterSoundEnabled {
                    SystemSound.playSound(named: soundName, volume: self.effectiveNotchSoundVolume)
                }
            } else {
                // Force system notification only — bypass showNotchNotification check
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = subtitle
                // Play the correct per-event sound for the system channel
                let soundEnabled: Bool
                let soundName: String
                switch eventType {
                case .fullRestore:
                    soundEnabled = self.store.systemSoundOnFullRestore
                    soundName = self.store.systemSoundNameFullRestore
                case .singleRestore:
                    soundEnabled = self.store.systemSoundOnSingleRestore
                    soundName = self.store.systemSoundNameSingleRestore
                case .displayChange:
                    soundEnabled = self.store.systemSoundOnDisplayChange
                    soundName = self.store.systemSoundNameDisplayChange
                case .snapshotUpdate:
                    soundEnabled = self.store.systemSoundOnSnapshotUpdate
                    soundName = self.store.systemSoundNameSnapshotUpdate
                case .desktopToggle:
                    soundEnabled = self.store.systemSoundOnDesktopToggle
                    soundName = self.store.systemSoundNameDesktopToggle
                case .permissionWarning:
                    soundEnabled = true
                    soundName = self.store.defaultNotificationSound
                }
                content.sound = soundEnabled && masterSoundEnabled ? .default : nil
                if soundEnabled && masterSoundEnabled {
                    SystemSound.playSound(named: soundName, volume: self.effectiveSystemSoundVolume)
                }
                let request = UNNotificationRequest(identifier: "preview-\(UUID().uuidString)", content: content, trigger: nil)
                UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
            }
        }
    }

    /// `nonisolated`: the whole body runs inside `DispatchQueue.main.async`, so
    /// it is safe from anywhere and being main-actor-bound only forced every
    /// off-actor caller to hop twice.
    nonisolated func deliverNotification(
        type: NotificationEventType,
        title: String,
        subtitle: String,
        isCompact: Bool = false,
        bundleID: String? = nil,
        appIcon: NSImage? = nil,
        triggerKey: String? = nil,
        layoutID: String? = nil,
        silent: Bool = false,
        suppressNotch: Bool = false,
        suppressSystemNotification: Bool = false,
        displayConnection: DisplayConnectionRestoreContext? = nil,
        helloPillSubtitles: [String]? = nil,
        helloPillEligibility: Bool? = nil
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let masterNotificationsEnabled = UserDefaults.standard.object(forKey: "masterNotificationsEnabled") as? Bool ?? true
            guard masterNotificationsEnabled else { return }
            let masterSoundEnabled = UserDefaults.standard.object(forKey: "masterSoundEnabled") as? Bool ?? true
            // 1. Notch Notification (suppressed while screen is locked to prevent LockScreen compositor flickering)
            let showNotch = UserDefaults.standard.object(forKey: "showNotchNotification") as? Bool ?? true
            var notchSoundWasPlayed = false
            if showNotch && !self.isScreenLocked && !suppressNotch {
                var shouldShowNotch = false
                var notchSoundEnabled = false
                var notchSoundName = self.store.defaultNotificationSound
                switch type {
                case .fullRestore:
                    shouldShowNotch = self.store.notchNotifyOnFullRestore
                    notchSoundEnabled = self.store.notchSoundOnFullRestore && masterSoundEnabled
                    notchSoundName = self.store.notchSoundNameFullRestore
                case .singleRestore:
                    shouldShowNotch = self.store.notchNotifyOnSingleRestore
                    notchSoundEnabled = self.store.notchSoundOnSingleRestore && masterSoundEnabled
                    notchSoundName = self.store.notchSoundNameSingleRestore
                case .displayChange:
                    shouldShowNotch = self.store.notchNotifyOnDisplayChange && !self.store.welcomeNotchPillEnabled
                    notchSoundEnabled = self.store.notchSoundOnDisplayChange && masterSoundEnabled && !self.store.welcomeNotchPillEnabled
                    notchSoundName = self.store.notchSoundNameDisplayChange
                case .snapshotUpdate:
                    shouldShowNotch = self.store.notchNotifyOnSnapshotUpdate
                    notchSoundEnabled = self.store.notchSoundOnSnapshotUpdate && masterSoundEnabled
                    notchSoundName = self.store.notchSoundNameSnapshotUpdate
                case .desktopToggle:
                    shouldShowNotch = self.store.notchNotifyOnDesktopToggle
                    notchSoundEnabled = self.store.notchSoundOnDesktopToggle && masterSoundEnabled
                    notchSoundName = self.store.notchSoundNameDesktopToggle
                case .permissionWarning:
                    shouldShowNotch = true
                    notchSoundEnabled = masterSoundEnabled
                    notchSoundName = "Hero"
                }

                if shouldShowNotch {
                    let shouldShowHelloPill: Bool = {
                        guard type == .fullRestore,
                              let layoutID,
                              !layoutID.isEmpty,
                              self.store.welcomeNotchPillEnabled else { return false }
                        if let helloPillEligibility {
                            return helloPillEligibility
                        }
                        if let displayConnection {
                            return displayConnection.showHelloPill
                        }
                        return self.evaluateWelcomeNotchPill(for: layoutID)
                    }()

                    if shouldShowHelloPill {
                        self.isFirstRestoreSinceLaunch = false
                        UserDefaults.standard.set(Date(), forKey: "lastWelcomeNotchDate")
                        var pillSubtitles = helloPillSubtitles ?? [subtitle]
                        if let connectionTitle = displayConnection?.title, !connectionTitle.isEmpty {
                            pillSubtitles.insert(connectionTitle, at: 0)
                        }
                        pillSubtitles.removeAll(where: \.isEmpty)

                        self.showWelcomeNotchPillDirect(
                            subtitle: pillSubtitles.first ?? subtitle,
                            subsequentSubtitles: Array(pillSubtitles.dropFirst())
                        )
                        notchSoundWasPlayed = self.store.welcomeNotchPillSoundEnabled && masterSoundEnabled
                    } else {
                        if let window = self.notchWindow, window.isVisible, window.isCompact == isCompact {
                            window.update(title: title, subtitle: subtitle, bundleID: bundleID, appIcon: appIcon)
                        } else {
                            let presentNotification = { [weak self] in
                                guard let self = self else { return }
                                self.notchWindow?.dismiss()
                                self.welcomeNotchWindow?.dismiss()
                                let window = NotchNotificationWindow(title: title, subtitle: subtitle, isCompact: isCompact, bundleID: bundleID, appIcon: appIcon)
                                if self.store.coexistWithVorssaintNotch {
                                    window.onDismissCompleted = {
                                        VorssaintNotchCoordinator.shared.didDismissPill()
                                    }
                                }
                                self.notchWindow = window
                                window.show()
                            }
                            if self.store.coexistWithVorssaintNotch {
                                VorssaintNotchCoordinator.shared.prepareForPill(completion: presentNotification)
                            } else {
                                presentNotification()
                            }
                        }

                        if notchSoundEnabled && !silent {
                            SystemSound.playSound(named: notchSoundName, volume: self.effectiveNotchSoundVolume)
                            notchSoundWasPlayed = true
                        }
                    }
                }
            }

            // 2. macOS System Notification (UNUserNotificationCenter)
            if self.store.showSystemNotification && !silent && !suppressSystemNotification {
                var shouldSend = false
                var systemSoundEnabled = false
                var systemSoundName = self.store.defaultNotificationSound
                switch type {
                case .fullRestore:
                    shouldSend = self.store.systemNotifyOnFullRestore
                    systemSoundEnabled = self.store.systemSoundOnFullRestore && masterSoundEnabled
                    systemSoundName = self.store.systemSoundNameFullRestore
                case .singleRestore:
                    shouldSend = self.store.systemNotifyOnSingleRestore
                    systemSoundEnabled = self.store.systemSoundOnSingleRestore && masterSoundEnabled
                    systemSoundName = self.store.systemSoundNameSingleRestore
                case .displayChange:
                    shouldSend = self.store.systemNotifyOnDisplayChange && !self.store.welcomeNotchPillEnabled
                    systemSoundEnabled = self.store.systemSoundOnDisplayChange && masterSoundEnabled && !self.store.welcomeNotchPillEnabled
                    systemSoundName = self.store.systemSoundNameDisplayChange
                case .snapshotUpdate:
                    shouldSend = self.store.systemNotifyOnSnapshotUpdate
                    systemSoundEnabled = self.store.systemSoundOnSnapshotUpdate && masterSoundEnabled
                    systemSoundName = self.store.systemSoundNameSnapshotUpdate
                case .desktopToggle:
                    shouldSend = self.store.systemNotifyOnDesktopToggle
                    systemSoundEnabled = self.store.systemSoundOnDesktopToggle && masterSoundEnabled
                    systemSoundName = self.store.systemSoundNameDesktopToggle
                case .permissionWarning:
                    shouldSend = true
                    systemSoundEnabled = masterSoundEnabled
                    systemSoundName = "Hero"
                }

                if shouldSend {
                    // Resolve quick-key trigger suffix for OS notification title
                    let resolvedTrigger = triggerKey ?? ( (isCompact && (subtitle == "fn" || subtitle == "⇪⇪")) ? subtitle : nil )
                    let triggerSuffix: String
                    if let trig = resolvedTrigger, !trig.isEmpty {
                        if trig == "fn" {
                            triggerSuffix = " — via 🌐 Fn"
                        } else if trig == "⇪⇪" {
                            triggerSuffix = " — via ⇪⇪"
                        } else {
                            triggerSuffix = " — via \(trig)"
                        }
                    } else {
                        triggerSuffix = ""
                    }

                    let osTitle = "\(title)\(triggerSuffix)"
                    let osBody = (subtitle == "fn" || subtitle == "⇪" || subtitle == "⇪⇪") ? "" : subtitle

                    self.sendSystemNotification(
                        title: osTitle,
                        subtitle: osBody,
                        playSound: systemSoundEnabled && !silent && !notchSoundWasPlayed,
                        soundName: systemSoundName
                    )
                }
            }
        }
    }

    private func sendSystemNotification(title: String, subtitle: String, playSound: Bool = true, soundName: String = "Stargaze") {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        if !subtitle.isEmpty {
            content.body = subtitle
        }
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.add(request) { error in
            if let error = error {
                Task { @MainActor in
                    WindowManager.shared.log("Failed to deliver system notification: \(error.localizedDescription)", level: .verbose, type: .system)
                }
            }
        }

        if playSound {
            SystemSound.playSound(named: soundName, volume: self.effectiveSystemSoundVolume)
        }
    }

    /// Effective volume for notch sounds, accounting for the 'Auto: 20% below system' setting.
    var effectiveNotchSoundVolume: Float {
        store.notchAutoVolumeBelowSystem ? 0.80 : Float(store.notchSoundVolume)
    }

    /// Effective volume for macOS system notifications, accounting for the 'Auto: 20% below system' setting.
    var effectiveSystemSoundVolume: Float {
        store.systemAutoVolumeBelowSystem ? 0.80 : Float(store.systemSoundVolume)
    }

    func previewSound(named soundName: String, volume: Float? = nil) {
        let vol = volume ?? self.effectiveNotchSoundVolume
        SystemSound.playSound(named: soundName, volume: vol)
    }

    func requestSystemNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            Task { @MainActor in
                WindowManager.shared.log("macOS notification authorization: \(granted)", level: .moderate, type: .system)
            }
        }
    }

    // UNUserNotificationCenterDelegate
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    // MARK: - Capture

    /// Window geometry as the window server currently reports it.
    ///
    /// Deliberately CG-only: no accessibility call, no permission, and no IPC
    /// to other applications, so it is cheap enough to run on every flush. It
    /// answers one question — has anything moved since the last sample.
    private func cgGeometrySignature() -> [CGWindowID: CGRect] {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [:] }

        var out: [CGWindowID: CGRect] = [:]
        for entry in windowList {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  entry[kCGWindowLayer as String] as? Int == 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width > 50, rect.height > 50 else { continue }
            out[id] = rect
        }
        return out
    }

    private func updateCoordinatedShrinkDetector(with frames: [CGWindowID: CGRect]) {
        let eligibleWindowIDs = Set(liveRecords.compactMap(\.cgWindowID))
        let detectorIsPaused = isHandlingDisplayChange
            || isSettlingContestedWindows
            || isSettlingRestoredLayout
            || isRestoreInFlight
            || isFocusedOnNonDesktopSpace
            || !WindowSpaces.isCurrentSpaceDesktop()

        if detectorIsPaused {
            coordinatedShrinkDetector.reset(with: frames, eligibleWindowIDs: eligibleWindowIDs)
            coordinatedShrinkDetectionNeedsRebase = true
            return
        }

        if coordinatedShrinkDetectionNeedsRebase {
            coordinatedShrinkDetector.reset(with: frames, eligibleWindowIDs: eligibleWindowIDs)
            coordinatedShrinkDetectionNeedsRebase = false
            return
        }

        switch coordinatedShrinkDetector.observe(frames, at: Date(), isSystemOverviewActive: isOverviewActive) {
        case .none:
            break
        case .activated(let windowCount):
            log("Detected coordinated shrink across \(windowCount) windows — suppressing auto-layout until the overview ends",
                level: .moderate, type: .autoSave)
        case .recovered:
            log("Coordinated window shrink ended — auto-layout capture resumed",
                level: .moderate, type: .autoSave)
        case .timedOut(let elapsed):
            log(String(format: "Coordinated window shrink guard timed out after %.1fs — resuming auto-layout capture", elapsed),
                level: .moderate, type: .autoSave)
        }
    }

    private func commitCoordinatedShrinkBaseline(using frames: [CGWindowID: CGRect],
                                                  for records: [WindowRecord]) {
        guard !isHandlingDisplayChange,
              !isSettlingContestedWindows,
              !isRestoreInFlight,
              !isOverviewActive else { return }

        let eligibleWindowIDs = Set(records.compactMap(\.cgWindowID))
        if coordinatedShrinkDetector.commitStable(frames, eligibleWindowIDs: eligibleWindowIDs, at: Date()) {
            log("Coordinated-shrink guard released after the overview ended",
                level: .moderate, type: .autoSave)
        }
    }

    private func invalidateCoordinatedShrinkBaseline() {
        coordinatedShrinkDetector.reset(with: [:], eligibleWindowIDs: [])
        coordinatedShrinkDetectionNeedsRebase = true
    }

    private struct CoordinatedShrinkDetector {
        enum Event {
            case none
            case activated(Int)
            case recovered
            case timedOut(TimeInterval)
        }

        private static let minimumWindowCount = 3
        private static let shrinkScale: CGFloat = 0.75
        private static let simultaneityWindow: TimeInterval = 1
        private static let recoveryTolerance: CGFloat = 12
        private static let maxSuppressionDuration: TimeInterval = 15

        private(set) var isActive = false
        private var activatedAt: Date?
        private var baselineFrames: [CGWindowID: CGRect] = [:]
        private var shrinkObservedAt: [CGWindowID: Date] = [:]
        private var shrinkOriginalFrames: [CGWindowID: CGRect] = [:]
        private var overviewWindowIDs: Set<CGWindowID> = []
        private var overviewOriginalFrames: [CGWindowID: CGRect] = [:]
        private var overviewEndObserved = false

        mutating func reset(with frames: [CGWindowID: CGRect],
                            eligibleWindowIDs: Set<CGWindowID>) {
            baselineFrames = Self.frames(frames, restrictedTo: eligibleWindowIDs)
            clearOverviewState()
            shrinkObservedAt.removeAll()
            shrinkOriginalFrames.removeAll()
        }

        mutating func noteOverviewEnded() {
            if isActive {
                overviewEndObserved = true
            }
        }

        mutating func observe(_ currentFrames: [CGWindowID: CGRect],
                              at now: Date,
                              isSystemOverviewActive: Bool) -> Event {
            guard !baselineFrames.isEmpty else { return .none }

            if isActive {
                let hasReturned = overviewWindowIDs.allSatisfy { windowID in
                    guard let original = overviewOriginalFrames[windowID],
                          let current = currentFrames[windowID] else { return false }
                    return Self.framesMatch(current, original, tolerance: Self.recoveryTolerance)
                }
                let elapsed = activatedAt.map { now.timeIntervalSince($0) } ?? 0
                let didTimeOut = !isSystemOverviewActive && elapsed >= Self.maxSuppressionDuration
                guard hasReturned || didTimeOut else { return .none }

                let trackedIDs = Set(baselineFrames.keys)
                baselineFrames = Self.frames(currentFrames, restrictedTo: trackedIDs)
                clearOverviewState()
                shrinkObservedAt.removeAll()
                shrinkOriginalFrames.removeAll()
                return hasReturned ? .recovered : .timedOut(elapsed)
            }

            // A previous resize only remains part of this burst while that
            // window is still at least 25% smaller than the frame it shrank from.
            for windowID in Array(shrinkObservedAt.keys) {
                guard let original = shrinkOriginalFrames[windowID],
                      let current = currentFrames[windowID],
                      Self.isCoordinatedShrink(current, relativeTo: original) else {
                    shrinkObservedAt.removeValue(forKey: windowID)
                    shrinkOriginalFrames.removeValue(forKey: windowID)
                    continue
                }
            }

            // Record the moment each known window crosses the shrink threshold.
            // The stable baseline is held until a capture settles, so gradual
            // Mission Control animations still count as one coordinated change.
            for (windowID, original) in baselineFrames where shrinkObservedAt[windowID] == nil {
                guard let current = currentFrames[windowID],
                      Self.isCoordinatedShrink(current, relativeTo: original) else { continue }
                shrinkObservedAt[windowID] = now
                shrinkOriginalFrames[windowID] = original
            }

            for (windowID, observedAt) in Array(shrinkObservedAt) {
                let age = now.timeIntervalSince(observedAt)
                if age < 0 || age > Self.simultaneityWindow {
                    shrinkObservedAt.removeValue(forKey: windowID)
                    shrinkOriginalFrames.removeValue(forKey: windowID)
                }
            }

            let events = shrinkObservedAt.sorted { $0.value < $1.value }
            for firstEvent in events {
                let windowIDs = Set(events.compactMap { event -> CGWindowID? in
                    let elapsed = event.value.timeIntervalSince(firstEvent.value)
                    return elapsed >= 0 && elapsed <= Self.simultaneityWindow ? event.key : nil
                })
                guard windowIDs.count >= Self.minimumWindowCount else { continue }

                var originalFrames: [CGWindowID: CGRect] = [:]
                for windowID in windowIDs {
                    if let original = shrinkOriginalFrames[windowID] {
                        originalFrames[windowID] = original
                    }
                }
                guard originalFrames.count >= Self.minimumWindowCount else { continue }

                isActive = true
                activatedAt = now
                overviewWindowIDs = Set(originalFrames.keys)
                overviewOriginalFrames = originalFrames
                return .activated(overviewWindowIDs.count)
            }

            return .none
        }

        /// Commits a settled, ordinary layout as the next comparison baseline.
        /// Recent shrink timestamps survive this commit so three windows that
        /// settle in sequence within one second still form one coordinated burst.
        mutating func commitStable(_ frames: [CGWindowID: CGRect],
                                   eligibleWindowIDs: Set<CGWindowID>,
                                   at now: Date) -> Bool {
            if isActive && overviewEndObserved {
                baselineFrames = Self.frames(frames, restrictedTo: eligibleWindowIDs)
                clearOverviewState()
                shrinkObservedAt.removeAll()
                shrinkOriginalFrames.removeAll()
                return true
            }
            guard !isActive else { return false }

            baselineFrames = Self.frames(frames, restrictedTo: eligibleWindowIDs)
            for (windowID, observedAt) in Array(shrinkObservedAt) {
                let age = now.timeIntervalSince(observedAt)
                if !eligibleWindowIDs.contains(windowID)
                    || age < 0
                    || age > Self.simultaneityWindow {
                    shrinkObservedAt.removeValue(forKey: windowID)
                    shrinkOriginalFrames.removeValue(forKey: windowID)
                }
            }
            return false
        }

        private mutating func clearOverviewState() {
            isActive = false
            activatedAt = nil
            overviewWindowIDs.removeAll()
            overviewOriginalFrames.removeAll()
            overviewEndObserved = false
        }

        private static func frames(_ source: [CGWindowID: CGRect],
                                   restrictedTo windowIDs: Set<CGWindowID>) -> [CGWindowID: CGRect] {
            var result: [CGWindowID: CGRect] = [:]
            for (windowID, frame) in source where windowIDs.contains(windowID) {
                result[windowID] = frame
            }
            return result
        }

        private static func isCoordinatedShrink(_ current: CGRect, relativeTo original: CGRect) -> Bool {
            original.width > 0
                && original.height > 0
                && current.width <= original.width * shrinkScale
                && current.height <= original.height * shrinkScale
        }

        private static func framesMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
            abs(lhs.origin.x - rhs.origin.x) <= tolerance
                && abs(lhs.origin.y - rhs.origin.y) <= tolerance
                && abs(lhs.width - rhs.width) <= tolerance
                && abs(lhs.height - rhs.height) <= tolerance
        }
    }

    private typealias WindowServerCaptureLogger = (String, LogLevel, EventType) -> Void

    private struct WindowServerCaptureResult {
        let records: [WindowRecord]
        let cachedAXWindowsByPID: [Int32: [AXWindowInfo]]
        let lastCGWindowsByPID: [Int32: [CGWindowBriefInfo]]
    }

    private func captureAllWindows(for fp: ScreenFingerprint, silent: Bool = false) -> [WindowRecord] {
        let result = Self.captureAllWindowsOffMain(
            for: fp,
            lastKnownWindows: lastKnownWindows,
            cachedAXWindowsByPID: cachedAXWindowsByPID,
            lastCGWindowsByPID: lastCGWindowsByPID,
            silent: silent,
            logger: { [weak self] message, level, type in
                self?.log(message, level: level, type: type)
            }
        )
        cachedAXWindowsByPID = result.cachedAXWindowsByPID
        lastCGWindowsByPID = result.lastCGWindowsByPID
        return result.records
    }

    private nonisolated static func captureAllWindowsOffMain(
        for fp: ScreenFingerprint,
        lastKnownWindows: [WindowID: (frame: CGRect, id: UUID)],
        cachedAXWindowsByPID initialCachedAXWindowsByPID: [Int32: [AXWindowInfo]],
        lastCGWindowsByPID initialLastCGWindowsByPID: [Int32: [CGWindowBriefInfo]],
        silent: Bool = false,
        logger: WindowServerCaptureLogger?
    ) -> WindowServerCaptureResult {
        var cachedAXWindowsByPID = initialCachedAXWindowsByPID
        var lastCGWindowsByPID = initialLastCGWindowsByPID
        var records: [WindowRecord] = []
        let screens = NSScreen.screens
        let primaryScreenHeight = screens.first?.frame.height ?? 0
        // Our own PID — exclude it everywhere so RememberMyWindows never appears
        // in captures, whether it runs as .regular or .accessory (after closing the window).
        let ownPID = ProcessInfo.processInfo.processIdentifier

        // Use .optionAll so we capture windows on ALL Spaces (including full-screen spaces).
        // .excludeDesktopElements removes dock, menu bar wallpaper panels, etc.
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            return WindowServerCaptureResult(
                records: [],
                cachedAXWindowsByPID: cachedAXWindowsByPID,
                lastCGWindowsByPID: lastCGWindowsByPID
            )
        }

        // Map of PID to NSRunningApplication for quick lookup.
        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { _, new in new }
        )

        // Build the set of valid CG-coordinate screen rects (top-left origin) so we can
        // distinguish real AX positions from virtual-Space coordinates.
        let primaryH = screens.first?.frame.height ?? 0
        let screenCGRects: [CGRect] = screens.map { s in
            // Convert AppKit frame (bottom-left origin) → CG frame (top-left origin)
            CGRect(x: s.frame.minX, y: primaryH - s.frame.maxY, width: s.frame.width, height: s.frame.height)
        }

        // Build the set of current CG window geometries per PID for Zero-IPC idle optimization
        var cgWindowsByPID: [Int32: [CGWindowBriefInfo]] = [:]
        for entry in windowList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPID,
                  let app = runningApps[pid],
                  (app.activationPolicy == .regular || app.activationPolicy == .accessory) else { continue }

            guard let windowID = entry[kCGWindowNumber as String] as? UInt32,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat,
                  let h = bounds["Height"] as? CGFloat,
                  let windowLayer = entry[kCGWindowLayer as String] as? Int,
                  windowLayer == 0 else { continue }

            guard w > 50, h > 50 else { continue }
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 else { continue }

            let frame = CGRect(x: x, y: y, width: w, height: h)
            cgWindowsByPID[pid, default: []].append(CGWindowBriefInfo(windowID: windowID, bounds: frame))
        }

        // Retrieve true window frames and full-screen status directly from the accessibility tree.
        // This is used to filter out system ghost windows and accurately identify full-screen windows.
        let axWindowsByPID = Self.getValidAXWindowsOffMain(
            runningApps: runningApps,
            screenCGRects: screenCGRects,
            cgWindowsByPID: cgWindowsByPID,
            cachedAXWindowsByPID: &cachedAXWindowsByPID,
            lastCGWindowsByPID: &lastCGWindowsByPID,
            logger: logger
        )

        // ── Leftovers the window server has not reaped ─────────────────────────
        // Closing a window does not remove its CGWindow entry. The entry keeps
        // the frame the window had, and it survives for as long as the app runs,
        // so a layout captured afterwards still contains a window the user
        // closed. Ghostty accounted for 13 of these on one desk, all reporting
        // the same frame as its one real window.
        //
        // A leftover belongs to no Space. That is the whole test, and it is the
        // only one that also leaves windows on other Spaces alone — those report
        // the Space they are parked on, while the accessibility tree reports
        // nothing at all for them.
        let spaceFilterActive = WindowSpaces.isAvailable
        var liveWindowIDs: Set<CGWindowID> = []
        var parkedWindowIDs: Set<CGWindowID> = []
        var fullScreenSpaceWindowIDs: Set<CGWindowID> = []
        var pidsWithNoLiveWindow: Set<Int32> = []
        if spaceFilterActive {
            let candidates = cgWindowsByPID.values.flatMap { $0.map { $0.windowID } }
            let spacesByWindow = WindowSpaces.spaces(of: candidates)
            let current = WindowSpaces.currentSpaces()
            if let fullScreenSpaceIDs = WindowSpaces.fullScreenSpaceIDs() {
                fullScreenSpaceWindowIDs = Set(spacesByWindow.compactMap { entry in
                    entry.value.contains(where: fullScreenSpaceIDs.contains) ? entry.key : nil
                })
            }
            liveWindowIDs = Set(spacesByWindow.filter { !$0.value.isEmpty }.keys)
            // Parked: real, but on a Space the user is not looking at. These are
            // the windows the accessibility tree will not describe, so they can
            // never be frame-matched and were being discarded as ghosts.
            parkedWindowIDs = Set(spacesByWindow.filter { entry in
                !entry.value.isEmpty && entry.value.allSatisfy { !current.contains($0) }
            }.keys)
            // An app the accessibility tree says has windows, but whose every
            // CGWindow reports no Space, is a contradiction rather than an app
            // with nothing open. Keep its entries: a window dropped from the
            // layout costs the user more than a stale record does.
            for (pid, windows) in cgWindowsByPID where axWindowsByPID[pid] != nil {
                if !windows.contains(where: { liveWindowIDs.contains($0.windowID) }) {
                    pidsWithNoLiveWindow.insert(pid)
                }
            }
            logger?("Spaces: current=\(current.sorted()) candidates=\(candidates.count) "
                + "onASpace=\(liveWindowIDs.count) parkedElsewhere=\(parkedWindowIDs.count) "
                + "appsWithNoLiveWindow=\(pidsWithNoLiveWindow.count)",
                .verbose, .system)
        }
        var leftoversDropped = 0
        var closedDropped = 0

        struct RawEntry {
            let entry: [String: Any]
            let pid: Int32
            let isOnScreen: Bool
            let area: CGFloat
            let zOrder: Int        // position in CGWindowList (front = lower index)
            let isAXFullScreen: Bool
            let isOnFullScreenSpace: Bool
            let frame: CGRect
            let matchedAXFrameIndex: Int // index into axWindowsByPID[pid]; -1 if no AX data
            /// Real, but on a Space the user is not on, so it has no accessibility
            /// frame to match and must bypass the ghost filter.
            var isParked: Bool = false
        }

        var groupedEntries: [Int32: [RawEntry]] = [:]
        var ghostCountByApp:  [Int32: Int] = [:]
        var zOrder = 0

        for entry in windowList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPID,
                  let app = runningApps[pid],
                  (app.activationPolicy == .regular || app.activationPolicy == .accessory) else { zOrder += 1; continue }

            guard let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat,
                  let h = bounds["Height"] as? CGFloat,
                  let windowLayer = entry[kCGWindowLayer as String] as? Int,
                  windowLayer == 0 else { zOrder += 1; continue }

            guard w > 50, h > 50 else { zOrder += 1; continue }

            // Filter out completely transparent ghost windows
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 else { zOrder += 1; continue }

            if spaceFilterActive,
               let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
               !liveWindowIDs.contains(windowID),
               !pidsWithNoLiveWindow.contains(pid) {
                leftoversDropped += 1
                zOrder += 1; continue
            }

            let isOnScreen = entry[kCGWindowIsOnscreen as String] as? Bool ?? false
            let title = entry[kCGWindowName as String] as? String ?? ""
            let cgFrame = CGRect(x: x, y: y, width: w, height: h)
            let windowID = entry[kCGWindowNumber as String] as? CGWindowID
            let isOnFullScreenSpace = windowID.map { fullScreenSpaceWindowIDs.contains($0) } ?? false
            var isAXFullScreen = false

            // --- Pre-filter obvious ghost windows ---
            // Only drop clearly-impossible sizes; real full-screen windows (even untitled) must survive.
            if !isOnScreen && title.isEmpty {
                if (w == 64 && h == 64) || (w == 500 && h == 500) || h < 70 {
                    zOrder += 1; continue
                }
            }

            // --- AX Frame Matching ---
            if let axWins = axWindowsByPID[pid] {
                var matchedIdx = -1

                for (i, aw) in axWins.enumerated() {
                    // x/w: 5px tolerance (CG and AX align closely for normal windows;
                    //   the old 10px was causing ghost windows like 1400x718 to match 1408x718)
                    // y/h: 35px tolerance (full-screen AX frames include the hidden menu bar, +~29px)
                    let xMatch = abs(aw.frame.origin.x - cgFrame.origin.x) < 5
                    let yMatch = abs(aw.frame.origin.y - cgFrame.origin.y) < 35
                    let wMatch = abs(aw.frame.width - cgFrame.width) < 5
                    let hMatch = abs(aw.frame.height - cgFrame.height) < 35

                    if xMatch && yMatch && wMatch && hMatch {
                        matchedIdx = i
                        isAXFullScreen = aw.isFullScreen
                        break
                    }
                }

                let isParked = spaceFilterActive && (windowID.map {
                    parkedWindowIDs.contains($0) || fullScreenSpaceWindowIDs.contains($0)
                } ?? false)

                if matchedIdx == -1 && !isParked {
                    // No accessibility frame and on the Space in front of the
                    // user, so there is nothing it could be but a ghost.
                    ghostCountByApp[pid, default: 0] += 1
                    zOrder += 1; continue
                }

                let raw = RawEntry(entry: entry, pid: pid, isOnScreen: isOnScreen,
                                   area: w * h, zOrder: zOrder, isAXFullScreen: isAXFullScreen,
                                   isOnFullScreenSpace: isOnFullScreenSpace,
                                   frame: cgFrame, matchedAXFrameIndex: matchedIdx,
                                   isParked: matchedIdx == -1 && isParked)
                groupedEntries[pid, default: []].append(raw)
            } else {
                // No AX data — deduplication will handle this app.
                let raw = RawEntry(entry: entry, pid: pid, isOnScreen: isOnScreen,
                                   area: w * h, zOrder: zOrder, isAXFullScreen: false,
                                   isOnFullScreenSpace: isOnFullScreenSpace,
                                   frame: cgFrame, matchedAXFrameIndex: -1)
                groupedEntries[pid, default: []].append(raw)
            }
            zOrder += 1
        }

        if leftoversDropped > 0 {
            logger?("Skipped \(leftoversDropped) window(s) that belong to no Space", .verbose, .system)
        } else if !spaceFilterActive {
            logger?("Space lookup unavailable — closed windows may persist in the layout",
                .verbose, .system)
        }

        // Log any apps where we silently dropped ghost windows
        for (pid, count) in ghostCountByApp {
            let name = runningApps[pid]?.localizedName ?? "pid\(pid)"
            _ = (count, name) // ghost drops are normal operation; only log if anomalously high
        }
        
        // --- Heuristic Deduplication for non-AX Apps ---
        var selectedEntries: [RawEntry] = []

        for (_, entries) in groupedEntries {
            let pid = entries.first!.pid

            if axWindowsByPID[pid] != nil {
                // AX data present. Each CGWindow was matched to a specific AX frame index.
                // Group by that index and keep only the OLDEST window per AX frame
                // (ghosts are always newer — higher kCGWindowNumber — than the real window).
                var bestPerAXFrame: [Int: RawEntry] = [:]
                for e in entries {
                    if e.isParked {
                        // Every parked entry carries index -1, so collapsing by
                        // index would keep one and lose the rest.
                        selectedEntries.append(e)
                        continue
                    }
                    let idx = e.matchedAXFrameIndex
                    if let existing = bestPerAXFrame[idx] {
                        let existNum = existing.entry[kCGWindowNumber as String] as? Int ?? Int.max
                        let newNum   = e.entry[kCGWindowNumber as String] as? Int ?? Int.max
                        if newNum < existNum { bestPerAXFrame[idx] = e }
                    } else {
                        bestPerAXFrame[idx] = e
                    }
                }
                let kept = bestPerAXFrame.values.sorted { $0.zOrder < $1.zOrder }
                // Duplicate drops are normal ghost-filter operation — no log needed
                selectedEntries.append(contentsOf: kept)
                continue
            }

            if spaceFilterActive {
                // The heuristic below exists only because CGWindowList alone
                // cannot tell a real window from a leftover, so it kept exactly
                // one entry for an app with nothing on screen — the oldest. An
                // app with four windows parked on another Space lost three of
                // them.
                //
                // Belonging to a Space is necessary but not sufficient. A closed
                // window can keep one: collapsing eight Spaces into one migrated
                // the leftovers onto the survivor, and they came back reporting
                // it. On that desk 15 entries claimed the Space the user was
                // looking at while being off screen.
                //
                // The Dock cannot settle whether those are minimised. With
                // "Minimise windows into application icon" switched on, a
                // minimised window gets no Dock tile at all, so an empty Dock
                // is consistent with both answers. `AXMinimized` is the signal
                // that separates them.
                //
                // Reaching here means the app vended no accessibility windows at
                // all — and accessibility does vend minimised ones — so the app
                // has nothing minimised either. An entry that is off screen while
                // claiming the Space in front of the user therefore cannot be a
                // window anyone can see.
                let kept = entries.filter { raw in
                    guard let id = raw.entry[kCGWindowNumber as String] as? CGWindowID else { return true }
                    if raw.isOnScreen { return true }
                    if parkedWindowIDs.contains(id) { return true }   // elsewhere, real
                    closedDropped += 1
                    return false
                }
                selectedEntries.append(contentsOf: kept)
                continue
            }

            let onScreen = entries.filter { $0.isOnScreen }

            if !onScreen.isEmpty {
                // App has on-screen windows — off-screen ones are macOS ghosts. Drop them silently.
                selectedEntries.append(contentsOf: onScreen)
            } else {
                let offScreen = entries.filter { !$0.isOnScreen }
                if offScreen.isEmpty { continue }

                if offScreen.count == 1 {
                    selectedEntries.append(offScreen[0])
                } else {
                    // Multiple off-screen windows — pick the oldest (real windows are created first).
                    let sorted = offScreen.sorted { a, b in
                        let numA = a.entry[kCGWindowNumber as String] as? Int ?? Int.max
                        let numB = b.entry[kCGWindowNumber as String] as? Int ?? Int.max
                        return numA < numB
                    }
                    let winner = sorted[0]
                    selectedEntries.append(winner)
                }
            }
        }
        
        // Reported after the selection loop, which is where the count is made.
        if closedDropped > 0 {
            logger?("Skipped \(closedDropped) closed window(s): off screen while claiming the current Space",
                .verbose, .system)
        }

        // Sort selected entries back to original zOrder
        selectedEntries.sort { $0.zOrder < $1.zOrder }

        // ── Convert raw entries → WindowRecords ────────────────────────────────
        // Key window index counter by bundleID rather than raw.pid so multiple
        // processes of the same application (helpers, relaunch transients) do
        // not both emit appWindowIndex: 0.
        var appWindowCounts: [String: Int] = [:]
        var currentZIndex = 0

        for raw in selectedEntries {
            guard let app = runningApps[raw.pid],
                  let bounds = raw.entry[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat,
                  let h = bounds["Height"] as? CGFloat else { continue }

            let appName  = app.localizedName ?? (raw.entry[kCGWindowOwnerName as String] as? String) ?? "Unknown"
            let bundleID = app.bundleIdentifier ?? appName
            let title    = raw.entry[kCGWindowName as String] as? String ?? ""

            // AppKit coords: (bottom-left origin)
            var appKitFrame = CGRect(x: x, y: primaryScreenHeight - y - h, width: w, height: h)

            // Find which screen this window primarily lives on
            let screen = screens.max(by: { s1, s2 in
                let area1 = s1.frame.intersection(appKitFrame).area
                let area2 = s2.frame.intersection(appKitFrame).area
                return area1 < area2
            }) ?? NSScreen.main

            if let s = screen {
                let intersectionArea = s.frame.intersection(appKitFrame).area
                // If a window is sliding across spaces during a transition (e.g. Finder or native full-screen animation)
                // or reported at disconnected virtual space coordinates, CGWindowList returns intermediate coordinates
                // outside the physical screen bounds. Clamp coordinates to the screen to prevent saving corrupted negative slide offsets.
                if intersectionArea == 0 || appKitFrame.origin.x < s.frame.minX - 20 {
                    appKitFrame.origin.x = max(s.frame.minX, appKitFrame.origin.x)
                } else if appKitFrame.origin.x > s.frame.maxX - 20 && appKitFrame.width > 100 {
                    appKitFrame.origin.x = min(s.frame.maxX - appKitFrame.width, appKitFrame.origin.x)
                }
                if intersectionArea == 0 || appKitFrame.origin.y < s.frame.minY - 20 {
                    appKitFrame.origin.y = max(s.frame.minY, appKitFrame.origin.y)
                }
            }

            let index = appWindowCounts[bundleID, default: 0]
            appWindowCounts[bundleID] = index + 1

            let rawCGID = (raw.entry[kCGWindowNumber as String] as? CGWindowID)
                ?? (raw.entry[kCGWindowNumber as String] as? Int).map { CGWindowID($0) }

            let wid = WindowID(appBundleID: bundleID, appName: appName, windowTitle: title, appWindowIndex: index)
            let recordID = lastKnownWindows[wid]?.id ?? UUID()

            var record = WindowRecord(
                id: recordID,
                windowID: wid,
                cgWindowID: rawCGID,
                globalFrame: appKitFrame,
                screenKey: fp.key,
                screenFrame: screen?.frame,
                screenName: screen?.localizedName ?? "Unknown Screen",
                savedAt: Date(),
                zIndex: currentZIndex
            )

            // AX sees a full-screen window only while its Space is active. Space
            // metadata also identifies a native full-screen window parked on a
            // different Space after the user returns to the desktop.
            if raw.isAXFullScreen || (raw.isOnFullScreenSpace && !raw.isOnScreen) {
                record.isNativeFullScreen = true
                record.isFullScreenMode = true
            } else if let s = screen {
                let matchesFrame = abs(appKitFrame.width - s.frame.width) < 2 && abs(appKitFrame.height - s.frame.height) < 2

                if matchesFrame {
                    // Perfectly matches the full physical screen frame (e.g. YouTube PWA full-screen).
                    record.isFullScreenMode = true
                } else if !raw.isOnScreen {
                    // Check the native full-screen "parked" signature against every connected screen.
                    // When a full-screen app is in its own Space, its CG window sits at the screen's
                    // top-left corner (or 29px below for the primary display's menu bar).
                    // This works for both built-in (x=0, y≈29) and external monitors (x=-588, y≈-1440).
                    let isParkedFullScreen = screens.contains { sc in
                        let scCGMinX = sc.frame.minX
                        let scCGMinY = primaryScreenHeight - sc.frame.maxY
                        let xOK = abs(raw.frame.origin.x - scCGMinX) < 5
                        let wOK = abs(raw.frame.width - sc.frame.width) < 5
                        let yAtTop        = abs(raw.frame.origin.y - scCGMinY) < 10
                        let yBelowMenuBar = abs(raw.frame.origin.y - scCGMinY - 29) < 10
                        return xOK && wOK && (yAtTop || yBelowMenuBar)
                    }
                    if isParkedFullScreen {
                        record.isNativeFullScreen = true
                        record.isFullScreenMode = true
                    }
                }
            }

            records.append(record)
            currentZIndex += 1
        }

        // Filter out auxiliary full-screen strips (such as Safari's sliding top toolbar)
        // so hovering the top bar in full-screen does not trigger false layout changes or blank thumbnails.
        records = records.filter { !records.isAuxiliaryFullScreenStrip($0) }

        if !silent {
            logger?("Scanned \(records.count) active windows via CGWindowList", .verbose, .system)
        }
        return WindowServerCaptureResult(
            records: records,
            cachedAXWindowsByPID: cachedAXWindowsByPID,
            lastCGWindowsByPID: lastCGWindowsByPID
        )
    }

    struct AXWindowInfo {
        let frame: CGRect
        let isFullScreen: Bool
        /// True when the window sits in the Dock rather than on a desktop.
        ///
        /// The accessibility tree still describes a minimised window, and it is
        /// still a window the user owns, so it must stay in the layout. It is
        /// also the only thing that separates a minimised window from one the
        /// tree keeps describing after it was closed — both are off screen, and
        /// both report the Space they were last on.
        let isMinimized: Bool
    }

    struct CGWindowBriefInfo: Equatable {
        let windowID: UInt32
        let bounds: CGRect
    }

    /// Retrieves all valid window frames and their full-screen status directly from the Accessibility API.
    /// Results are cached per-PID. When AX returns empty or virtual-space coordinates (app not frontmost),
    /// the last known good cache is used instead to guarantee frame matching still works.
    private nonisolated static func getValidAXWindowsOffMain(
        runningApps: [Int32: NSRunningApplication],
        screenCGRects: [CGRect],
        cgWindowsByPID: [Int32: [CGWindowBriefInfo]],
        cachedAXWindowsByPID: inout [Int32: [AXWindowInfo]],
        lastCGWindowsByPID: inout [Int32: [CGWindowBriefInfo]],
        logger: WindowServerCaptureLogger?
    ) -> [Int32: [AXWindowInfo]] {
        var result: [Int32: [AXWindowInfo]] = [:]
        
        // Prune cache for apps that are no longer running
        let activePIDs = Set(runningApps.keys)
        let stalePIDs = cachedAXWindowsByPID.keys.filter { !activePIDs.contains($0) }
        stalePIDs.forEach { cachedAXWindowsByPID.removeValue(forKey: $0) }
        let staleCGPIDs = lastCGWindowsByPID.keys.filter { !activePIDs.contains($0) }
        staleCGPIDs.forEach { lastCGWindowsByPID.removeValue(forKey: $0) }

        for (pid, app) in runningApps {
            guard app.activationPolicy == .regular || app.activationPolicy == .accessory else { continue }
            
            // Finder's AX tree only exposes the desktop background pseudo-window (e.g. 2560x2372),
            // not real folder windows. Including it would cause every Finder CGWindow to fail
            // frame-matching and be discarded as a ghost. Finder is handled by heuristic deduplication.
            if app.bundleIdentifier == "com.apple.finder" { continue }

            // Zero-IPC Idle Optimization: Skip AX query if the app has no active CG windows
            // or if window IDs and bounds have not changed since the last check.
            guard let currentCGWindows = cgWindowsByPID[pid], !currentCGWindows.isEmpty else {
                lastCGWindowsByPID.removeValue(forKey: pid)
                cachedAXWindowsByPID.removeValue(forKey: pid)
                continue
            }

            if let lastCGWindows = lastCGWindowsByPID[pid],
               lastCGWindows == currentCGWindows,
               let cachedAX = cachedAXWindowsByPID[pid] {
                // Geometry is completely identical. Safe to skip AX IPC queries and reuse cache!
                result[pid] = cachedAX
                continue
            }

            let axApp = createAXElement(for: pid)
            var windowsRef: CFTypeRef?
            var wins: [AXUIElement] = []
            
            // Try standard windows attribute
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let foundWins = windowsRef as? [AXUIElement] {
                wins = foundWins
            }
            
            // If empty, try children attribute (common fallback for non-standard apps)
            if wins.isEmpty {
                if AXUIElementCopyAttributeValue(axApp, kAXChildrenAttribute as CFString, &windowsRef) == .success,
                   let children = windowsRef as? [AXUIElement] {
                    wins = children.filter { child in
                        var roleRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
                           let role = roleRef as? String {
                            if role == kAXWindowRole { return true }
                            var subroleRef: CFTypeRef?
                            if AXUIElementCopyAttributeValue(child, kAXSubroleAttribute as CFString, &subroleRef) == .success,
                               let subrole = subroleRef as? String {
                                return subrole == kAXStandardWindowSubrole ||
                                       subrole == kAXFloatingWindowSubrole ||
                                       subrole == kAXDialogSubrole
                            }
                        }
                        return false
                    }
                }
            }

            var axWins: [AXWindowInfo] = []
            for win in wins {
                AXUIElementSetMessagingTimeout(win, 0.15)
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef)
                AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef)
                
                var pos = CGPoint.zero
                var size = CGSize.zero
                if let posVal = axValue(posRef), AXValueGetValue(posVal, .cgPoint, &pos) {}
                if let sizeVal = axValue(sizeRef), AXValueGetValue(sizeVal, .cgSize, &size) {}
                
                var fsRef: CFTypeRef?
                var isFullScreen = false
                if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
                   let fsVal = fsRef as? Bool {
                    isFullScreen = fsVal
                }

                var minRef: CFTypeRef?
                var isMinimized = false
                if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
                   let minVal = minRef as? Bool {
                    isMinimized = minVal
                }
                
                // Only accept windows whose origin lands within a real connected screen (in CG coords).
                // When an app is not frontmost and in its own full-screen Space, AX reports the window
                // at the virtual Space position, which is far outside all physical screen bounds.
                // Example: Antigravity on Dell full-screen → AX reports (-588, -1440) when not frontmost,
                // but the Dell's CG rect is (-588, -508) to (1972, 932). The y=-1440 is out of all screens.
                let windowCGOrigin = CGPoint(x: pos.x, y: pos.y)
                let isOnAnyScreen = screenCGRects.contains { rect in
                    let expanded = rect.insetBy(dx: -50, dy: -50)
                    return expanded.contains(windowCGOrigin)
                }
                // Ignore tiny auxiliary windows (toolbars, panels < 50×50).
                // These match no CGWindow (which also has a >50×50 guard) and would pollute the cache,
                // causing real full-screen windows to fail frame-matching on the next capture cycle.
                let isSizeable = size.width > 50 && size.height > 50
                if isOnAnyScreen && isSizeable {
                    axWins.append(AXWindowInfo(frame: CGRect(origin: pos, size: size),
                                               isFullScreen: isFullScreen,
                                               isMinimized: isMinimized))
                }
            }
            
            if !axWins.isEmpty {
                // Fresh AX data from an on-screen position — update cache.
                let wasStale = cachedAXWindowsByPID[pid] == nil
                let appLabel = app.localizedName ?? "pid\(pid)"
                let fsSuffix = axWins.contains(where: { $0.isFullScreen }) ? " [fullscreen]" : ""
                let minCount = axWins.filter { $0.isMinimized }.count
                let minSuffix = minCount > 0 ? " [\(minCount) minimised]" : ""
                if wasStale {
                    logger?("💾 AX cache POPULATED for \(appLabel): \(axWins.count) frame(s)\(fsSuffix)\(minSuffix)", .verbose, .system)
                }
                cachedAXWindowsByPID[pid] = axWins
                lastCGWindowsByPID[pid] = currentCGWindows
                result[pid] = axWins
            } else if let cached = cachedAXWindowsByPID[pid], !WindowSpaces.isAvailable {
                // AX returned nothing useful (app is backgrounded / in its own full-screen Space).
                // Use the last known good frames so ghost-window filtering still works correctly.
                //
                // Only without the Space lookup. Reaching here means this app's CG
                // geometry has changed since those frames were cached — the
                // identical-geometry case returned early above — so the cache is
                // stale by definition, and a stale frame matches nothing, which
                // discards the real window as a ghost. Preview vanished from every
                // capture that way. With Spaces available the window is recognised
                // as parked instead, which is what the cache was standing in for.
                lastCGWindowsByPID[pid] = currentCGWindows
                result[pid] = cached
            } else {
                cachedAXWindowsByPID.removeValue(forKey: pid)
                lastCGWindowsByPID.removeValue(forKey: pid)
                // No fresh data and no cache — deduplication will handle it.
                // (Normal for apps that haven't been focused since launch.)
            }
        }
        return result
    }

    // MARK: - Permission Check & Auto-Recovery

    /// Starts continuous background permission tracking to handle login race conditions and macOS TCC initialization.
    func startPermissionMonitoring() {
        refreshAccessibilityPermissionStatus()

        // Poll only while permission is missing. Once it is granted, the two
        // activation observers below catch a revoke, because the user has to
        // switch apps to reach System Settings.
        stopPermissionPolling()
        if !hasAccessibilityPermission {
            startPermissionPolling()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAccessibilityPermissionStatus()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAccessibilityPermissionStatus()
            }
        }
    }

    private func startPermissionPolling() {
        guard permissionCheckTimer == nil else { return }
        permissionCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAccessibilityPermissionStatus()
            }
        }
    }

    private func stopPermissionPolling() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
    }

    /// Re-evaluates AXIsProcessTrusted() and triggers auto-recovery when permissions become active.
    func refreshAccessibilityPermissionStatus() {
        let current = AXIsProcessTrusted()
        if current != hasAccessibilityPermission {
            hasAccessibilityPermission = current
            handlePermissionTransition(to: current)
        }
    }

    private func handlePermissionTransition(to granted: Bool) {
        if granted {
            log("Accessibility permission detected as ACTIVE. Initializing tracking, observers, and shortcuts.", level: .necessary, type: .system)
            stopPermissionPolling()
            if isTracking && !store.usePollingMode {
                startAXObservers()
            }
            scheduleAXEventFlush(delay: 0)
            DesktopToggleManager.shared.start()
            if store.quickKeyRestoreEnabled && !store.autoSaveEnabled {
                QuickKeyRestoreManager.shared.setup()
            }
        } else {
            log("Accessibility permission is inactive or missing. Waiting for macOS TCC initialization...", level: .moderate, type: .system)
            startPermissionPolling()
        }
    }

    /// Prompts the user to grant Accessibility permission (shows system dialog once).
    func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue(): true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
        refreshAccessibilityPermissionStatus()
    }

    /// Manually re-checks permissions (e.g. from user UI interaction).
    func checkAccessibilityPermissionManually() {
        refreshAccessibilityPermissionStatus()
    }

    /// Explicitly opens the macOS System Settings Privacy & Security > Accessibility pane.
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Toggles a bundle ID in the custom web apps set.
    func toggleCustomWebApp(bundleID: String) {
        if store.customWebAppBundleIDs.contains(bundleID) {
            store.customWebAppBundleIDs.remove(bundleID)
        } else {
            store.customWebAppBundleIDs.insert(bundleID)
        }
        persist()
    }

    /// Silently checks Finder Automation permission using AEDeterminePermissionToAutomateTarget.
    /// Never shows a dialog — reads TCC state only.
    var hasFinderAutomationPermission: Bool {
        guard let finder = NSRunningApplication
                .runningApplications(withBundleIdentifier: "com.apple.finder")
                .first else { return false }
        var pid = finder.processIdentifier
        var target = AEAddressDesc()
        let createErr = AECreateDesc(typeKernelProcessID, &pid, MemoryLayout<pid_t>.size, &target)
        guard createErr == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        let status = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, false)
        return status == noErr
    }

    /// Triggers the macOS Automation permission dialog for Finder.
    /// Only call from a user-initiated action — this will show the system dialog.
    func requestFinderAutomationPermission() {
        guard let finder = NSRunningApplication
                .runningApplications(withBundleIdentifier: "com.apple.finder")
                .first else {
            var error: NSDictionary?
            _ = NSAppleScript(source: "tell application \"Finder\" to get name")?.executeAndReturnError(&error)
            return
        }
        var pid = finder.processIdentifier
        var target = AEAddressDesc()
        let createErr = AECreateDesc(typeKernelProcessID, &pid, MemoryLayout<pid_t>.size, &target)
        guard createErr == noErr else { return }
        defer { AEDisposeDesc(&target) }
        
        let status = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, true)
        if status == errAEEventNotPermitted {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
        } else {
            var error: NSDictionary?
            _ = NSAppleScript(source: "tell application \"Finder\" to get name")?.executeAndReturnError(&error)
        }
    }

    /// Restores a single app's windows on a background queue. Calls `completion` on the main thread when all windows are in place.
    func restoreSingleAppBackground(snapshot: LayoutSnapshot, bundleID: String, showNotification: Bool = true, completion: (() -> Void)? = nil) {
        let appRecords = snapshot.records.filter { $0.windowID.appBundleID == bundleID || $0.windowID.appName == bundleID }
        guard !appRecords.isEmpty else { return }

        // Read the main-actor state here, not inside the background block. The
        // block genuinely runs off the main actor, so reaching back into it
        // from there is a data race rather than a formality — and the target
        // frames depend on the screen layout, which is main-actor state too.
        guard hasAccessibilityPermission else { return }
        let plannedFrames = appRecords.map { calculateTargetFrame(for: $0) }

        DispatchQueue.global(qos: .userInitiated).async {
            let runningApps = NSWorkspace.shared.runningApplications
            guard let app = runningApps.first(where: { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID }) else { return }

            let axApp = WindowManager.createAXElement(for: app.processIdentifier)
            var windowsRef: CFTypeRef?
            var wins: [AXUIElement] = []
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let foundWins = windowsRef as? [AXUIElement] {
                wins = foundWins
            }

            guard !wins.isEmpty else { return }

            let screens = NSScreen.screens
            let primaryScreenH = screens.first?.frame.height ?? 1080

            for (idx, win) in wins.enumerated() {
                let recordIdx = idx < appRecords.count ? idx : 0
                let record = appRecords[recordIdx]
                let targetFrame = plannedFrames[recordIdx]
                let axX = targetFrame.origin.x
                let axY = primaryScreenH - targetFrame.origin.y - targetFrame.height
                let axW = targetFrame.width
                let axH = targetFrame.height

                if record.isNativeFullScreen || record.isFullScreenMode {
                    var pos = CGPoint(x: axX, y: axY)
                    if let v = AXValueCreate(.cgPoint, &pos) {
                        _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v)
                    }
                    var sz = CGSize(width: axW, height: axH)
                    if let v = AXValueCreate(.cgSize, &sz) {
                        _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v)
                    }
                    if record.isNativeFullScreen {
                        _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
                    }
                } else {
                    let currentFrame = self.getCurrentFrame(of: win)
                    let currentScreen: NSScreen?
                    if let cur = currentFrame {
                        let curMid = CGPoint(x: cur.midX, y: primaryScreenH - cur.midY)
                        currentScreen = screens.first { $0.frame.contains(curMid) } ?? screens.first
                    } else {
                        currentScreen = screens.first
                    }
                    
                    let targetMid = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
                    let targetScreen = screens.first { $0.frame.contains(targetMid) } ?? screens.first

                    let currentScreenArea = (currentScreen?.frame.width ?? 1920) * (currentScreen?.frame.height ?? 1080)
                    let targetScreenArea = (targetScreen?.frame.width ?? 1920) * (targetScreen?.frame.height ?? 1080)
                    let isMovingToSmallerScreen = targetScreen != currentScreen && targetScreenArea < currentScreenArea

                    var targetPos = CGPoint(x: axX, y: axY)
                    var targetSize = CGSize(width: axW, height: axH)

                    if isMovingToSmallerScreen {
                        // Pre-shrink so window can enter smaller target bounds freely
                        let maxAllowedW = min(axW, (targetScreen?.visibleFrame.width ?? axW))
                        let maxAllowedH = min(axH, (targetScreen?.visibleFrame.height ?? axH))
                        var preShrinkSize = CGSize(width: maxAllowedW, height: maxAllowedH)
                        if let v = AXValueCreate(.cgSize, &preShrinkSize) {
                            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v)
                        }
                        if let v = AXValueCreate(.cgPoint, &targetPos) {
                            _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v)
                        }
                        if let v = AXValueCreate(.cgSize, &targetSize) {
                            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v)
                        }
                    } else {
                        // Move to position first, then apply size
                        if let v = AXValueCreate(.cgPoint, &targetPos) {
                            _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v)
                        }
                        if let v = AXValueCreate(.cgSize, &targetSize) {
                            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v)
                        }
                    }

                    // Settle & verification loop (up to 3 passes) to guarantee position + size
                    let axTargetFrame = CGRect(x: axX, y: axY, width: axW, height: axH)
                    for _ in 1...3 {
                        usleep(40_000) // 40ms settle
                        if let current = self.getCurrentFrame(of: win) {
                            if abs(current.origin.x - axTargetFrame.origin.x) <= 4 &&
                               abs(current.origin.y - axTargetFrame.origin.y) <= 4 &&
                               abs(current.size.width - axTargetFrame.size.width) <= 4 &&
                               abs(current.size.height - axTargetFrame.size.height) <= 4 {
                                break
                            }
                            if let v = AXValueCreate(.cgPoint, &targetPos) {
                                _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v)
                            }
                            if let v = AXValueCreate(.cgSize, &targetSize) {
                                _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v)
                            }
                        }
                    }
                }
            }

            if showNotification {
                let appName = appRecords.first?.windowID.appName ?? bundleID
                // Pre-fetch the icon on the background thread before menu modal loop can block AppKit lookups
                let prefetchedIcon: NSImage? = app.icon
                    ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
                self.deliverNotification(
                    type: .singleRestore,
                    title: "\(appName) \(lz("Restored"))",
                    subtitle: "",
                    isCompact: true,
                    bundleID: bundleID,
                    appIcon: prefetchedIcon
                )
            }

            if let completion = completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    // MARK: - Restore

    private struct ResolvedTarget {
        let record: WindowRecord
        let element: AXUIElement
        let targetFrame: CGRect
        let liveRecord: WindowRecord?
    }

    private struct AppResolutionOutcome {
        var targets: [ResolvedTarget] = []
        var deferred: Bool = false
        var recordsWithoutAWindow: Set<UUID> = []
        var recordsHeldUntilShown: Set<UUID> = []
        var heldUntilShown: HeldUntilShown? = nil
    }

    private struct PhaseAppBatch {
        let bundleID: String
        let app: NSRunningApplication
        let records: [WindowRecord]
        let allowBroadcast: Bool
    }

    private static func isAXFullScreen(_ element: AXUIElement) -> Bool {
        var fsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &fsRef) == .success,
              let val = fsRef as? Bool else {
            return false
        }
        return val
    }

    /// Switches focus back to the Desktop Space if the user triggered a full restore
    /// while inside a full-screen or non-desktop Space, so Phase 1 can reach desktop windows.
    private func ensureFocusedOnDesktopSpaceIfNeeded() async {
        guard !WindowSpaces.isCurrentSpaceDesktop() else { return }
        log("Full restore started while on a non-desktop Space — switching to Desktop Space first", level: .moderate, type: .restore)
        if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            finder.activate()
        }
        for _ in 1...24 { // up to ~1.2s
            try? await Task.sleep(nanoseconds: 50_000_000)
            if WindowSpaces.isCurrentSpaceDesktop() {
                try? await Task.sleep(nanoseconds: 200_000_000)
                return
            }
        }
    }

    private func isAppAlreadyFullScreenOnTargetScreen(
        appRecords: [WindowRecord],
        liveRecords: [WindowRecord]
    ) -> Bool {
        let isTemplateRecord = appRecords.count == 1
            && appRecords[0].cgWindowID == nil
            && appRecords[0].windowID.windowTitle.isEmpty

        if isTemplateRecord, let template = appRecords.first {
            guard template.isNativeFullScreen || template.isFullScreenMode else { return false }
            let liveAppWindows = liveRecords.filter {
                $0.windowID.appBundleID == template.windowID.appBundleID
            }
            guard !liveAppWindows.isEmpty else { return false }
            return liveAppWindows.allSatisfy { liveWindow in
                guard liveWindow.isNativeFullScreen || liveWindow.isFullScreenMode else { return false }
                return liveWindow.screenName == template.screenName
                    || (liveWindow.screenFrame != nil && template.screenFrame != nil
                        && abs(liveWindow.screenFrame!.origin.x - template.screenFrame!.origin.x) < 5
                        && abs(liveWindow.screenFrame!.origin.y - template.screenFrame!.origin.y) < 5)
            }
        }

        return appRecords.allSatisfy { record in
            guard record.isNativeFullScreen || record.isFullScreenMode else { return false }
            guard let lr = liveRecords.first(where: {
                if let targetCGID = record.cgWindowID, let liveCGID = $0.cgWindowID, targetCGID == liveCGID {
                    return true
                }
                return $0.windowID.appBundleID == record.windowID.appBundleID &&
                (record.windowID.windowTitle.isEmpty ? $0.windowID.appWindowIndex == record.windowID.appWindowIndex : $0.windowID.windowTitle == record.windowID.windowTitle)
            }) else { return false }
            guard lr.isNativeFullScreen || lr.isFullScreenMode else { return false }
            return lr.screenName == record.screenName
                || (lr.screenFrame != nil && record.screenFrame != nil
                    && abs(lr.screenFrame!.origin.x - record.screenFrame!.origin.x) < 5
                    && abs(lr.screenFrame!.origin.y - record.screenFrame!.origin.y) < 5)
        }
    }

    private func matchingLiveRecord(for record: WindowRecord, in liveRecords: [WindowRecord]) -> WindowRecord? {
        let appLive = liveRecords.filter { $0.windowID.appBundleID == record.windowID.appBundleID }
        if let targetCGID = record.cgWindowID,
           let match = appLive.first(where: { $0.cgWindowID == targetCGID }) {
            return match
        }
        if !record.windowID.windowTitle.isEmpty,
           let match = appLive.first(where: { $0.windowID.windowTitle == record.windowID.windowTitle }) {
            return match
        }
        if let match = appLive.first(where: { $0.windowID.appWindowIndex == record.windowID.appWindowIndex }) {
            return match
        }
        return appLive.count == 1 ? appLive.first : nil
    }

    private func resolveTargetsForApp(
        bundleID: String,
        appRecords: [WindowRecord],
        app: NSRunningApplication,
        liveRecords: [WindowRecord],
        allowActivateWhenEmpty: Bool,
        requireFullScreenAXWindowIfAvailable: Bool,
        allowBroadcastExtraWindows: Bool
    ) async -> AppResolutionOutcome {
        var outcome = AppResolutionOutcome()
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        var windowListRef: CFTypeRef?
        var wins: [AXUIElement] = []
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowListRef) == .success,
           let foundWins = windowListRef as? [AXUIElement] {
            wins = foundWins
        }

        let hasLiveWindow = liveRecords.contains(where: { $0.windowID.appBundleID == bundleID })
        let currentlyInFullScreenSpace = liveRecords.contains(where: {
            $0.windowID.appBundleID == bundleID && $0.isNativeFullScreen
        }) || WindowManager.isOnFullScreenSpace(pid: pid)

        // An app parked on another regular Desktop Space (not a full-screen Space)
        // must never be activated just to read AX windows, to avoid jumping Spaces
        // unnecessarily during a restore.
        let parkedOnOtherRegularDesktop = wins.isEmpty
            && WindowManager.isParkedOnAnotherSpace(pid: pid)
            && !currentlyInFullScreenSpace

        let needsFullScreenFocus = requireFullScreenAXWindowIfAvailable
            && currentlyInFullScreenSpace
            && !wins.contains(where: { Self.isAXFullScreen($0) })

        if parkedOnOtherRegularDesktop {
            self.log("↪️ '\(bundleID)' is parked on another Space — not activating it", level: .verbose, type: .restore)
        } else if hasLiveWindow && ((wins.isEmpty && allowActivateWhenEmpty) || needsFullScreenFocus) {
            // Activate the app and retry — necessary for full-screen Space occupants
            app.activate()
            for _ in 1...4 {
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
                if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowListRef) == .success,
                   let foundWins = windowListRef as? [AXUIElement], !foundWins.isEmpty {
                    wins = foundWins
                    if !needsFullScreenFocus || wins.contains(where: { Self.isAXFullScreen($0) }) {
                        break
                    }
                }
            }
        }

        if wins.isEmpty {
            // Final fallback: kAXChildren (for non-standard apps like VLC)
            if AXUIElementCopyAttributeValue(appElement, kAXChildrenAttribute as CFString, &windowListRef) == .success,
               let children = windowListRef as? [AXUIElement] {
                wins = children.filter { child in
                    var roleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
                       let role = roleRef as? String {
                        if role == kAXWindowRole { return true }
                        var subroleRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(child, kAXSubroleAttribute as CFString, &subroleRef) == .success,
                           let subrole = subroleRef as? String {
                            return subrole == kAXStandardWindowSubrole ||
                                   subrole == kAXFloatingWindowSubrole ||
                                   subrole == kAXDialogSubrole
                        }
                    }
                    return false
                }
            }
        }

        guard !wins.isEmpty else {
            if hasLiveWindow {
                outcome.deferred = true
                self.log("⏸️ Holding \(appRecords.count) window(s) of '\(bundleID)' — parked on another Space, will restore on the way there",
                         level: .moderate, type: .restore)
            } else {
                self.log("⏭️ Skipping '\(bundleID)' — app has no windows", level: .verbose, type: .restore)
            }
            return outcome
        }

        // When exiting full-screen in Phase 2, prioritize AX windows currently in full-screen
        var unclaimed = requireFullScreenAXWindowIfAvailable
            ? wins.sorted { Self.isAXFullScreen($0) && !Self.isAXFullScreen($1) }
            : wins
        var matchedTargetsForApp: [ResolvedTarget] = []

        func getTitle(of el: AXUIElement) -> String {
            var tv: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &tv) == .success,
               let t = tv as? String {
                return t
            }
            return ""
        }

        func makeResolvedTarget(record: WindowRecord,
                                element: AXUIElement,
                                targetFrame: CGRect) -> ResolvedTarget {
            let elementCGWindowID = WindowManager.windowNumber(of: element)
            let isGenericTemplate = record.cgWindowID == nil
                && record.windowID.windowTitle.isEmpty
                && record.windowID.appWindowIndex == 0
            let title = getTitle(of: element)
            let liveRecord: WindowRecord?
            if let elementCGWindowID {
                liveRecord = liveRecords.first { $0.cgWindowID == elementCGWindowID }
            } else if !title.isEmpty {
                liveRecord = liveRecords.first {
                    $0.windowID.appBundleID == record.windowID.appBundleID
                        && $0.windowID.windowTitle == title
                }
            } else if isGenericTemplate {
                liveRecord = nil
            } else {
                liveRecord = liveRecords.first {
                    $0.windowID.appBundleID == record.windowID.appBundleID
                        && $0.windowID.appWindowIndex == record.windowID.appWindowIndex
                }
            }

            var targetRecord = record
            if let liveRecord {
                targetRecord = WindowRecord(
                    id: record.id,
                    windowID: liveRecord.windowID,
                    cgWindowID: liveRecord.cgWindowID,
                    globalFrame: record.globalFrame,
                    screenKey: record.screenKey,
                    screenFrame: record.screenFrame,
                    screenName: record.screenName,
                    savedAt: record.savedAt,
                    zIndex: liveRecord.zIndex,
                    isFullScreenMode: record.isFullScreenMode,
                    isNativeFullScreen: record.isNativeFullScreen
                )
            } else if let elementCGWindowID {
                targetRecord.cgWindowID = elementCGWindowID
            } else if isGenericTemplate, !title.isEmpty {
                targetRecord = WindowRecord(
                    id: record.id,
                    windowID: WindowID(appBundleID: record.windowID.appBundleID,
                                       appName: record.windowID.appName,
                                       windowTitle: title,
                                       appWindowIndex: record.windowID.appWindowIndex),
                    cgWindowID: nil,
                    globalFrame: record.globalFrame,
                    screenKey: record.screenKey,
                    screenFrame: record.screenFrame,
                    screenName: record.screenName,
                    savedAt: record.savedAt,
                    zIndex: record.zIndex,
                    isFullScreenMode: record.isFullScreenMode,
                    isNativeFullScreen: record.isNativeFullScreen
                )
            }

            return ResolvedTarget(record: targetRecord,
                                  element: element,
                                  targetFrame: targetFrame,
                                  liveRecord: liveRecord)
        }

        func matchScore(_ rec: WindowRecord, _ el: AXUIElement) -> CGFloat? {
            guard let frame = self.getCurrentFrame(of: el) else { return nil }
            let targetSize = rec.globalFrame.size
            let targetAspect = targetSize.width / max(targetSize.height, 1)
            let elAspect = frame.width / max(frame.height, 1)
            let aspectDiff = abs(elAspect - targetAspect)
            let targetArea = targetSize.width * targetSize.height
            let elArea = frame.width * frame.height
            let areaDiff = abs(elArea - targetArea) / max(targetArea, 1)
            return aspectDiff * 2.0 + areaDiff
        }

        // Pass 0: CGWindowID match
        for rec in appRecords {
            guard let cgid = rec.cgWindowID,
                  let idx = unclaimed.firstIndex(where: { WindowManager.windowNumber(of: $0) == cgid })
            else { continue }
            let element = unclaimed[idx]
            if let own = matchScore(rec, element),
               let best = unclaimed.compactMap({ matchScore(rec, $0) }).min(),
               own > best {
                continue
            }
            unclaimed.remove(at: idx)
            let target = self.calculateTargetFrame(for: rec)
            matchedTargetsForApp.append(makeResolvedTarget(record: rec, element: element, targetFrame: target))
        }

        // Pass 1: Exact title match
        for rec in appRecords {
            if matchedTargetsForApp.contains(where: { $0.record.id == rec.id }) { continue }
            guard !rec.windowID.windowTitle.isEmpty else { continue }
            if let idx = unclaimed.firstIndex(where: { getTitle(of: $0) == rec.windowID.windowTitle }) {
                let element = unclaimed.remove(at: idx)
                let target = self.calculateTargetFrame(for: rec)
                matchedTargetsForApp.append(makeResolvedTarget(record: rec, element: element, targetFrame: target))
            }
        }

        // Pass 2: Fuzzy title match
        for rec in appRecords {
            if matchedTargetsForApp.contains(where: { $0.record.id == rec.id }) { continue }
            guard !rec.windowID.windowTitle.isEmpty else { continue }
            let targetTitle = rec.windowID.windowTitle
            if let idx = unclaimed.firstIndex(where: {
                let t = getTitle(of: $0)
                return t.contains(targetTitle) || targetTitle.contains(t)
            }) {
                let element = unclaimed.remove(at: idx)
                let target = self.calculateTargetFrame(for: rec)
                matchedTargetsForApp.append(makeResolvedTarget(record: rec, element: element, targetFrame: target))
            }
        }

        // Pass 3: Size and aspect ratio similarity
        let unmatchedRecords = appRecords.filter { rec in
            !matchedTargetsForApp.contains(where: { $0.record.id == rec.id })
        }
        var scoredPairs: [(recordIndex: Int, element: AXUIElement, score: CGFloat)] = []
        for (recordIndex, rec) in unmatchedRecords.enumerated() {
            for el in unclaimed {
                if let score = matchScore(rec, el) {
                    scoredPairs.append((recordIndex, el, score))
                }
            }
        }
        scoredPairs.sort { $0.score < $1.score }

        var claimedRecordIndices = Set<Int>()
        for pair in scoredPairs {
            guard !claimedRecordIndices.contains(pair.recordIndex) else { continue }
            guard let idx = unclaimed.firstIndex(where: { CFEqual($0, pair.element) }) else { continue }
            let element = unclaimed.remove(at: idx)
            let rec = unmatchedRecords[pair.recordIndex]
            claimedRecordIndices.insert(pair.recordIndex)
            let target = self.calculateTargetFrame(for: rec)
            matchedTargetsForApp.append(makeResolvedTarget(record: rec, element: element, targetFrame: target))
        }

        // Pass 4: Fallback index match
        let remainingRecords = appRecords.filter { rec in
            !matchedTargetsForApp.contains(where: { $0.record.id == rec.id })
        }
        let sortedRemaining = remainingRecords.sorted(by: { $0.windowID.appWindowIndex < $1.windowID.appWindowIndex })
        var recordsWithNoWindow = 0
        for rec in sortedRemaining {
            guard !unclaimed.isEmpty else {
                recordsWithNoWindow += 1
                outcome.recordsWithoutAWindow.insert(rec.id)
                continue
            }
            let element = unclaimed.removeFirst()
            let target = self.calculateTargetFrame(for: rec)
            matchedTargetsForApp.append(makeResolvedTarget(record: rec, element: element, targetFrame: target))
        }
        if recordsWithNoWindow > 0 {
            self.log("↩️ '\(bundleID)': skipped \(recordsWithNoWindow) saved window(s) that no longer exist — \(wins.count) live window(s) for \(appRecords.count) record(s)",
                     level: .moderate, type: .restore)
        }

        // Hold minimised or hidden windows until shown
        let appHidden = app.isHidden
        var minimisedHere: [AXUIElement] = []
        matchedTargetsForApp.removeAll { target in
            let minimised = WindowManager.isMinimised(target.element)
            guard appHidden || minimised else { return false }
            if minimised { minimisedHere.append(target.element) }
            outcome.recordsHeldUntilShown.insert(target.record.id)
            return true
        }
        unclaimed.removeAll { appHidden || WindowManager.isMinimised($0) }
        if appHidden || !minimisedHere.isEmpty {
            outcome.heldUntilShown = HeldUntilShown(minimisedWindows: minimisedHere, appWasHidden: appHidden)
            let why = appHidden ? "the app is hidden" : "\(minimisedHere.count) minimised"
            self.log("⏸️ Holding window(s) of '\(bundleID)' — \(why); will restore when shown",
                     level: .moderate, type: .restore)
        }

        // Broadcast mode for extra unclaimed windows
        if allowBroadcastExtraWindows, let templateRecord = appRecords.first {
            let target = self.calculateTargetFrame(for: templateRecord)
            for extraWin in unclaimed {
                matchedTargetsForApp.append(makeResolvedTarget(record: templateRecord,
                                                               element: extraWin,
                                                               targetFrame: target))
            }
            unclaimed.removeAll()
        }

        outcome.targets = matchedTargetsForApp
        return outcome
    }

    private func applyResolvedTargets(
        _ targets: [ResolvedTarget],
        snapshotName: String,
        generationAtStart: Int,
        primaryScreenH: CGFloat,
        animated: Bool,
        updatedRunningApps: [Int32: NSRunningApplication],
        displayRestoreToken: DisplayRestoreToken? = nil
    ) async -> (restoredCount: Int, didModifyAnyWindow: Bool, abandoned: Bool) {
        var restoredCount = 0
        var didModifyAnyWindow = false

        for targetItem in targets {
            guard self.displayChangeGeneration == generationAtStart else {
                self.log("⏹️ Abandoning the restore of '\(snapshotName)' — the displays changed while it was placing windows", level: .moderate, type: .restore)
                return (restoredCount, didModifyAnyWindow, true)
            }
            if let displayRestoreToken,
               !self.validateDisplayRestore(displayRestoreToken, stage: "window placement") {
                return (restoredCount, didModifyAnyWindow, true)
            }
            let record = targetItem.record
            let appName = record.windowID.appBundleID
            let target = targetItem.targetFrame

            if !updatedRunningApps.values.contains(where: { $0.bundleIdentifier == appName || $0.localizedName == appName }) {
                continue
            }

            if (record.isNativeFullScreen || record.isFullScreenMode) {
                let liveRecord = targetItem.liveRecord
                if let liveRecord = liveRecord, liveRecord.isNativeFullScreen || liveRecord.isFullScreenMode {
                    let sameScreen = liveRecord.screenName == record.screenName ||
                                     (liveRecord.screenFrame != nil && record.screenFrame != nil &&
                                      abs(liveRecord.screenFrame!.origin.x - record.screenFrame!.origin.x) < 5 &&
                                      abs(liveRecord.screenFrame!.origin.y - record.screenFrame!.origin.y) < 5)
                    if sameScreen {
                        self.log("ℹ️ Skipping '\(appName)' — already full-screen on target display", level: .verbose, type: .restore)
                        continue
                    }
                }
            }

            self.log("→ Restoring '\(appName)' window", level: .verbose)

            var success = false
            var windowModified = false

            let liveRecord = targetItem.liveRecord
            let res = await self.restoreViaAX(
                win: targetItem.element,
                record: record,
                targetFrame: target,
                primaryScreenH: primaryScreenH,
                liveRecord: liveRecord,
                animated: animated,
                displayRestoreToken: displayRestoreToken
            )
            success = res.success
            windowModified = res.didModify

            if let displayRestoreToken,
               !self.validateDisplayRestore(displayRestoreToken, stage: "after AX window placement") {
                didModifyAnyWindow = didModifyAnyWindow || windowModified
                return (restoredCount, didModifyAnyWindow, true)
            }

            if !success {
                if let displayRestoreToken,
                   !self.validateDisplayRestore(displayRestoreToken, stage: "before AppleScript fallback") {
                    didModifyAnyWindow = didModifyAnyWindow || windowModified
                    return (restoredCount, didModifyAnyWindow, true)
                }
                self.log("⚠️ AX failed or unavailable for '\(appName)', trying AppleScript...", level: .verbose, type: .system)
                success = await self.restoreViaOsascript(record: record, targetFrame: target, primaryScreenH: primaryScreenH)
                windowModified = true
                if let displayRestoreToken,
                   !self.validateDisplayRestore(displayRestoreToken, stage: "after AppleScript fallback") {
                    didModifyAnyWindow = didModifyAnyWindow || windowModified
                    return (restoredCount, didModifyAnyWindow, true)
                }
            }

            if windowModified {
                didModifyAnyWindow = true
            }

            if success {
                restoredCount += 1
                if record.isNativeFullScreen {
                    // Allow macOS Space transition to settle before restoring subsequent windows
                    try? await Task.sleep(nanoseconds: 800_000_000) // 800ms
                }
            }
        }

        return (restoredCount, didModifyAnyWindow, false)
    }

    /// Quick verification and correction pass on Desktop windows right before Phase 3 switches
    /// Spaces into full-screen, ensuring non-full-screen windows (including any foreground app)
    /// are settled in their exact positions before focus leaves the Desktop Space.
    private func verifyDesktopTargetsBeforeFullScreenEntry(
        _ desktopTargets: [ResolvedTarget],
        generationAtStart: Int,
        primaryScreenH: CGFloat,
        displayRestoreToken: DisplayRestoreToken? = nil
    ) async {
        let verifiable = desktopTargets.filter { !$0.record.isNativeFullScreen && !$0.record.isFullScreenMode }
        guard !verifiable.isEmpty else { return }

        try? await Task.sleep(nanoseconds: 250_000_000)

        for _ in 1...3 {
            guard self.displayChangeGeneration == generationAtStart else { return }
            if let displayRestoreToken,
               !self.validateDisplayRestore(displayRestoreToken, stage: "desktop target verification") {
                return
            }
            var anyMismatched = false
            for target in verifiable {
                if let displayRestoreToken,
                   !self.validateDisplayRestore(displayRestoreToken, stage: "desktop target verification") {
                    return
                }
                let wanted = target.targetFrame
                let axY = primaryScreenH - wanted.origin.y - wanted.height
                let wantedAX = CGRect(x: wanted.origin.x, y: axY, width: wanted.width, height: wanted.height)
                if let currentAX = Self.axFrame(of: target.element),
                   Self.framesAgree(currentAX, wantedAX) {
                    continue
                }
                anyMismatched = true
                var position = CGPoint(x: wanted.origin.x, y: axY)
                var size = wanted.size
                if let v = AXValueCreate(.cgPoint, &position) {
                    _ = AXUIElementSetAttributeValue(target.element, kAXPositionAttribute as CFString, v)
                }
                if let v = AXValueCreate(.cgSize, &size) {
                    _ = AXUIElementSetAttributeValue(target.element, kAXSizeAttribute as CFString, v)
                }
            }
            if !anyMismatched { break }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    private func restore(snapshot: LayoutSnapshot, animated: Bool, specificAppBundleID: String? = nil, isAppLaunch: Bool = false, showNotification: Bool = true, skipCommandSend: Bool = false, triggerSubtitle: String? = nil, displayConnection: DisplayConnectionRestoreContext? = nil, displayRestoreToken: DisplayRestoreToken? = nil, completion: (@MainActor () -> Void)? = nil) {
        let fp = ScreenFingerprint.current()

        if let displayRestoreToken {
            guard snapshot.screenKey == displayRestoreToken.screenKey,
                  validateDisplayRestore(displayRestoreToken, stage: "restore entry") else {
                log(
                    "Skipping display restore: snapshot key \(snapshot.screenKey) does not match expected key \(displayRestoreToken.screenKey)",
                    level: .moderate,
                    type: .restore
                )
                return
            }
        }

        if !hasAccessibilityPermission {
            log("⚠️ Accessibility permission not active — grant it in System Settings › Privacy & Security › Accessibility / Device Control", level: .necessary)
            if specificAppBundleID == nil {
                statusMessage = "Accessibility permission required"
            }
            // Don't return — still attempt AppleScript fallback for each window
        }

        let primaryScreenH = NSScreen.screens.first?.frame.height ?? 0
        let ownProcessName = ProcessInfo.processInfo.processName  // e.g. "RememberMyWindows"

        let records: [WindowRecord]
        if let targetApp = specificAppBundleID {
            records = snapshot.records.filter { $0.windowID.appBundleID == targetApp || $0.windowID.appName == targetApp }
            if records.isEmpty { return }
            log("Starting auto-restoration for \(targetApp) (\(records.count) windows)", level: .necessary, type: .restore)
        } else {
            records = snapshot.records
            log("Starting restoration of \(records.count) windows for \(fp.readableName)", level: .necessary, type: .restore)
            statusMessage = "Restoring \(records.count) windows…"
        }

        MenuBarIconManager.shared.triggerActionState(minDuration: 0.6)

        // Every restore funnels through here, so this is the one place the hold
        // has to be raised. The class is @MainActor, so the Task below inherits
        // that isolation and `defer` releases the hold on every path out of it,
        // including the early returns.
        restoresInFlight += 1
        invalidateCoordinatedShrinkBaseline()
        hasPendingMovementWaitingForDesktop = false
        pendingMovementScreenKey = nil
        autoSaveStore?.discardPendingMovement(reason: "restore started")
        if !isAppLaunch {
            isSettlingRestoredLayout = true
            restoreSettlingTask?.cancel()
        }

        // A display change that starts after this restore makes its layout the
        // wrong one. Measured on a dual-to-laptop unplug: the restore for a
        // transient one-display state ran on for sixteen seconds alongside the
        // restore for the laptop, both writing the same windows. So every stage
        // that writes a frame asks first whether the displays have moved on.
        let generationAtStart = displayChangeGeneration

        Task { [self] in
            var didQueueRestoreNotification = false
            var didScheduleSettlingReset = false
            defer {
                if let displayConnection,
                   displayConnection.showHelloPill,
                   !didQueueRestoreNotification,
                   self.displayChangeGeneration == generationAtStart {
                    self.deliverDisplayConnectionNotchFallback(title: displayConnection.title)
                }
                if !isAppLaunch && !didScheduleSettlingReset {
                    self.isSettlingRestoredLayout = false
                }
                self.restoresInFlight -= 1
            }
            if let displayRestoreToken,
               !self.validateDisplayRestore(displayRestoreToken, stage: "restore task start") {
                return
            }
            let runningApps = Dictionary(
                NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
                uniquingKeysWith: { _, new in new }
            )
            let fp = ScreenFingerprint.current()
            var liveRecords = self.captureAllWindows(for: fp, silent: true)

            var resolvedTargets: [ResolvedTarget] = []
            var deferredBundleIDs: Set<String> = []
            /// Records describing windows that no longer exist, so nothing was
            /// written for them.
            var recordsWithoutAWindow: Set<UUID> = []
            /// Records whose window is not displayed: minimised, or its app is
            /// hidden. Held instead, and restored when it is shown.
            var recordsHeldUntilShown: Set<UUID> = []
            var heldUntilShownByApp: [String: HeldUntilShown] = [:]

            let externalRecords = records.filter { $0.windowID.appBundleID != Bundle.main.bundleIdentifier && $0.windowID.appBundleID != ownProcessName }
            let groupedRecords = Dictionary(grouping: externalRecords, by: { $0.windowID.appBundleID })

            // Optional: Launch closed apps sequentially if enabled for full restore
            if specificAppBundleID == nil && self.store.launchMissingAppsOnRestore && !snapshot.isAutoSave {
                let missingBundleIDs = groupedRecords.keys.filter { bundleID in
                    !runningApps.values.contains { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID }
                }

                if !missingBundleIDs.isEmpty {
                    self.log("🚀 Launching \(missingBundleIDs.count) closed application(s) for full restore...", level: .necessary, type: .restore)
                    for (index, bundleID) in missingBundleIDs.enumerated() {
                        if let displayRestoreToken,
                           !self.validateDisplayRestore(displayRestoreToken, stage: "before launching apps") {
                            return
                        }
                        let sampleName = groupedRecords[bundleID]?.first?.windowID.appName ?? bundleID
                        if showNotification {
                            self.deliverNotification(
                                type: .fullRestore,
                                title: "Opening \(sampleName)",
                                subtitle: "Launching app (\(index + 1)/\(missingBundleIDs.count))...",
                                isCompact: true,
                                bundleID: bundleID
                            )
                        }

                        let launched: Bool
                        let resolvedURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                            ?? WindowManager.applicationURL(named: sampleName)
                        if let appURL = resolvedURL {
                            let configuration = NSWorkspace.OpenConfiguration()
                            configuration.activates = false
                            configuration.addsToRecentItems = false
                            launched = await WindowManager.launch(appURL, configuration: configuration)
                        } else {
                            launched = false
                        }

                        if launched {
                            self.log("✅ Successfully launched '\(sampleName)'", level: .moderate, type: .restore)
                            // Allow application window subsystem to initialize safely
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                        } else {
                            self.log("⚠️ Could not launch '\(sampleName)'", level: .moderate, type: .restore)
                        }
                        if let displayRestoreToken,
                           !self.validateDisplayRestore(displayRestoreToken, stage: "after launching app") {
                            return
                        }
                    }
                }
            }

            // Refresh running applications map after launching missing apps
            let updatedRunningApps = Dictionary(
                NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
                uniquingKeysWith: { _, new in new }
            )

            // Pre-check if single-app windows were already in place before restoration.
            let wasAlreadyInPlace: Bool = {
                guard specificAppBundleID != nil, !records.isEmpty else { return false }
                var claimedLiveIDs = Set<UUID>()
                for record in records {
                    let appLive = liveRecords.filter {
                        $0.windowID.appBundleID == record.windowID.appBundleID && !claimedLiveIDs.contains($0.id)
                    }
                    guard !appLive.isEmpty else { return false }

                    let matchingLR: WindowRecord?
                    if let targetCGID = record.cgWindowID, let match = appLive.first(where: { $0.cgWindowID == targetCGID }) {
                        matchingLR = match
                    } else if !record.windowID.windowTitle.isEmpty,
                       let match = appLive.first(where: { $0.windowID.windowTitle == record.windowID.windowTitle }) {
                        matchingLR = match
                    } else if let match = appLive.first(where: { $0.windowID.appWindowIndex == record.windowID.appWindowIndex }) {
                        matchingLR = match
                    } else if appLive.count == 1 {
                        matchingLR = appLive.first
                    } else {
                        return false
                    }

                    guard let lr = matchingLR else { return false }
                    claimedLiveIDs.insert(lr.id)

                    let wantsFS = record.isNativeFullScreen || record.isFullScreenMode
                    let liveFS = lr.isNativeFullScreen || lr.isFullScreenMode
                    if wantsFS != liveFS {
                        return false
                    }

                    if wantsFS {
                        let sameScreen = lr.screenName == record.screenName ||
                            (lr.screenFrame != nil && record.screenFrame != nil &&
                             abs(lr.screenFrame!.origin.x - record.screenFrame!.origin.x) < 5 &&
                             abs(lr.screenFrame!.origin.y - record.screenFrame!.origin.y) < 5)
                        if !sameScreen { return false }
                    } else {
                        let target = self.calculateTargetFrame(for: record)
                        let tol: CGFloat = 2.0
                        let close = abs(lr.globalFrame.origin.x - target.origin.x) <= tol &&
                                    abs(lr.globalFrame.origin.y - target.origin.y) <= tol &&
                                    abs(lr.globalFrame.width - target.width) <= tol &&
                                    abs(lr.globalFrame.height - target.height) <= tol
                        if !close { return false }
                    }
                }
                return true
            }()

            func recordResolutionOutcome(_ outcome: AppResolutionOutcome, for bundleID: String) {
                resolvedTargets.append(contentsOf: outcome.targets)
                if outcome.deferred {
                    deferredBundleIDs.insert(bundleID)
                }
                recordsWithoutAWindow.formUnion(outcome.recordsWithoutAWindow)
                recordsHeldUntilShown.formUnion(outcome.recordsHeldUntilShown)
                if let appHeld = outcome.heldUntilShown {
                    if let existingHeld = heldUntilShownByApp[bundleID] {
                        heldUntilShownByApp[bundleID] = HeldUntilShown(
                            minimisedWindows: existingHeld.minimisedWindows + appHeld.minimisedWindows,
                            appWasHidden: existingHeld.appWasHidden || appHeld.appWasHidden
                        )
                    } else {
                        heldUntilShownByApp[bundleID] = appHeld
                    }
                }
            }

            var restoredCount = 0
            var didModifyAnyWindow = false

            // 1. Restore our own windows (RememberMyWindows)
            let ownRecords = records.filter { $0.windowID.appBundleID == Bundle.main.bundleIdentifier || $0.windowID.appBundleID == ownProcessName }
            for record in ownRecords {
                if let displayRestoreToken,
                   !self.validateDisplayRestore(displayRestoreToken, stage: "own window placement") {
                    return
                }
                let target = self.calculateTargetFrame(for: record)
                let success = await MainActor.run { [weak self] in
                    guard let self else { return false }
                    if let displayRestoreToken,
                       !self.validateDisplayRestore(displayRestoreToken, stage: "inside own window placement") {
                        return false
                    }
                    if let win = NSApplication.shared.windows.first(where: { $0.title == record.windowID.windowTitle }) {
                        if abs(win.frame.origin.x - target.origin.x) > 2 ||
                           abs(win.frame.origin.y - target.origin.y) > 2 ||
                           abs(win.frame.width - target.width) > 2 ||
                           abs(win.frame.height - target.height) > 2 {
                            didModifyAnyWindow = true
                            if animated {
                                win.animator().setFrame(target, display: true)
                            } else {
                                win.setFrame(target, display: true)
                            }
                        }
                        self.log("✅ Own window '\(record.windowID.windowTitle)' restored", level: .verbose)
                        return true
                    }
                    return false
                }
                if let displayRestoreToken,
                   !self.validateDisplayRestore(displayRestoreToken, stage: "after own window placement") {
                    return
                }
                if success {
                    restoredCount += 1
                }
            }

            if specificAppBundleID == nil {
                // ---------- Full Restore: Pre-Phase Desktop Switch & 3-Phase Execution ----------
                // If started while inside a full-screen Space, return to Desktop first so Phase 1
                // can resolve and place all desktop windows cleanly.
                if !WindowSpaces.isCurrentSpaceDesktop() {
                    await self.ensureFocusedOnDesktopSpaceIfNeeded()
                    liveRecords = self.captureAllWindows(for: ScreenFingerprint.current(), silent: true)
                }

                var phase1Batches: [PhaseAppBatch] = []
                var phase2Batches: [PhaseAppBatch] = []
                var phase3Batches: [PhaseAppBatch] = []

                for bundleID in groupedRecords.keys.sorted() {
                    guard self.displayChangeGeneration == generationAtStart else {
                        self.log("⏹️ Abandoning the restore of '\(snapshot.name)' — the displays changed while it was partitioning windows", level: .moderate, type: .restore)
                        return
                    }
                    guard let appRecords = groupedRecords[bundleID] else { continue }
                    guard let app = updatedRunningApps.values.first(where: { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID }) else {
                        self.log("⏭️ Skipping '\(bundleID)' — app is not running", level: .verbose, type: .restore)
                        continue
                    }

                    if self.isAppAlreadyFullScreenOnTargetScreen(appRecords: appRecords, liveRecords: liveRecords) {
                        self.log("ℹ️ Skipping AX resolution & activation for '\(bundleID)' — already full-screen on target display", level: .verbose, type: .restore)
                        continue
                    }

                    let fullScreenRecords = appRecords.filter { $0.isNativeFullScreen || $0.isFullScreenMode }
                    let normalRecords = appRecords.filter { !$0.isNativeFullScreen && !$0.isFullScreenMode }

                    if !normalRecords.isEmpty {
                        let appLive = liveRecords.filter { $0.windowID.appBundleID == bundleID }
                        let currentlyInFullScreenSpace = appLive.contains(where: { $0.isNativeFullScreen })
                            || WindowManager.isOnFullScreenSpace(pid: app.processIdentifier)

                        if !currentlyInFullScreenSpace {
                            phase1Batches.append(PhaseAppBatch(
                                bundleID: bundleID,
                                app: app,
                                records: normalRecords,
                                allowBroadcast: fullScreenRecords.isEmpty
                            ))
                        } else if appLive.isEmpty || appLive.allSatisfy({ $0.isNativeFullScreen }) {
                            phase2Batches.append(PhaseAppBatch(
                                bundleID: bundleID,
                                app: app,
                                records: normalRecords,
                                allowBroadcast: fullScreenRecords.isEmpty
                            ))
                        } else {
                            var desktopSplit: [WindowRecord] = []
                            var exitFSSplit: [WindowRecord] = []
                            for rec in normalRecords {
                                if self.matchingLiveRecord(for: rec, in: appLive)?.isNativeFullScreen == true {
                                    exitFSSplit.append(rec)
                                } else {
                                    desktopSplit.append(rec)
                                }
                            }
                            if !desktopSplit.isEmpty {
                                phase1Batches.append(PhaseAppBatch(
                                    bundleID: bundleID,
                                    app: app,
                                    records: desktopSplit,
                                    allowBroadcast: false
                                ))
                            }
                            if !exitFSSplit.isEmpty {
                                phase2Batches.append(PhaseAppBatch(
                                    bundleID: bundleID,
                                    app: app,
                                    records: exitFSSplit,
                                    allowBroadcast: false
                                ))
                            }
                        }
                    }

                    if !fullScreenRecords.isEmpty {
                        phase3Batches.append(PhaseAppBatch(
                            bundleID: bundleID,
                            app: app,
                            records: fullScreenRecords,
                            allowBroadcast: normalRecords.isEmpty
                        ))
                    }
                }

                // Phase 1: Restore dimensions and positions of desktop non-full-screen apps first
                var desktopPhaseTargets: [ResolvedTarget] = []
                for batch in phase1Batches {
                    guard self.displayChangeGeneration == generationAtStart else {
                        self.log("⏹️ Abandoning the restore of '\(snapshot.name)' — the displays changed during Phase 1", level: .moderate, type: .restore)
                        return
                    }
                    let outcome = await self.resolveTargetsForApp(
                        bundleID: batch.bundleID,
                        appRecords: batch.records,
                        app: batch.app,
                        liveRecords: liveRecords,
                        allowActivateWhenEmpty: false,
                        requireFullScreenAXWindowIfAvailable: false,
                        allowBroadcastExtraWindows: batch.allowBroadcast
                    )
                    recordResolutionOutcome(outcome, for: batch.bundleID)
                    desktopPhaseTargets.append(contentsOf: outcome.targets)
                }

                if !desktopPhaseTargets.isEmpty {
                    let phase1Result = await self.applyResolvedTargets(
                        desktopPhaseTargets,
                        snapshotName: snapshot.name,
                        generationAtStart: generationAtStart,
                        primaryScreenH: primaryScreenH,
                        animated: animated,
                        updatedRunningApps: updatedRunningApps,
                        displayRestoreToken: displayRestoreToken
                    )
                    restoredCount += phase1Result.restoredCount
                    if phase1Result.didModifyAnyWindow { didModifyAnyWindow = true }
                    if phase1Result.abandoned { return }
                }

                // Phase 2: Focus & exit full-screen for opened apps that need to return to Desktop
                var phase2AppliedTargets: [ResolvedTarget] = []
                for batch in phase2Batches {
                    guard self.displayChangeGeneration == generationAtStart else {
                        self.log("⏹️ Abandoning the restore of '\(snapshot.name)' — the displays changed during Phase 2", level: .moderate, type: .restore)
                        return
                    }
                    let outcome = await self.resolveTargetsForApp(
                        bundleID: batch.bundleID,
                        appRecords: batch.records,
                        app: batch.app,
                        liveRecords: liveRecords,
                        allowActivateWhenEmpty: true,
                        requireFullScreenAXWindowIfAvailable: true,
                        allowBroadcastExtraWindows: batch.allowBroadcast
                    )
                    recordResolutionOutcome(outcome, for: batch.bundleID)
                    guard !outcome.targets.isEmpty else { continue }
                    let phase2Result = await self.applyResolvedTargets(
                        outcome.targets,
                        snapshotName: snapshot.name,
                        generationAtStart: generationAtStart,
                        primaryScreenH: primaryScreenH,
                        animated: animated,
                        updatedRunningApps: updatedRunningApps,
                        displayRestoreToken: displayRestoreToken
                    )
                    restoredCount += phase2Result.restoredCount
                    if phase2Result.didModifyAnyWindow { didModifyAnyWindow = true }
                    if phase2Result.abandoned { return }
                    phase2AppliedTargets.append(contentsOf: outcome.targets)
                }

                // Lock in Desktop placements (including any configured non-full-screen frontmost app)
                // before Phase 3 transitions Spaces into full-screen.
                if !phase3Batches.isEmpty && (!desktopPhaseTargets.isEmpty || !phase2AppliedTargets.isEmpty) {
                    await self.verifyDesktopTargetsBeforeFullScreenEntry(
                        desktopPhaseTargets + phase2AppliedTargets,
                        generationAtStart: generationAtStart,
                        primaryScreenH: primaryScreenH,
                        displayRestoreToken: displayRestoreToken
                    )
                }

                // Phase 3: Focus & restore apps that need to enter full-screen
                for batch in phase3Batches {
                    guard self.displayChangeGeneration == generationAtStart else {
                        self.log("⏹️ Abandoning the restore of '\(snapshot.name)' — the displays changed during Phase 3", level: .moderate, type: .restore)
                        return
                    }
                    let outcome = await self.resolveTargetsForApp(
                        bundleID: batch.bundleID,
                        appRecords: batch.records,
                        app: batch.app,
                        liveRecords: liveRecords,
                        allowActivateWhenEmpty: true,
                        requireFullScreenAXWindowIfAvailable: false,
                        allowBroadcastExtraWindows: batch.allowBroadcast
                    )
                    recordResolutionOutcome(outcome, for: batch.bundleID)
                    guard !outcome.targets.isEmpty else { continue }
                    let phase3Result = await self.applyResolvedTargets(
                        outcome.targets,
                        snapshotName: snapshot.name,
                        generationAtStart: generationAtStart,
                        primaryScreenH: primaryScreenH,
                        animated: animated,
                        updatedRunningApps: updatedRunningApps,
                        displayRestoreToken: displayRestoreToken
                    )
                    restoredCount += phase3Result.restoredCount
                    if phase3Result.didModifyAnyWindow { didModifyAnyWindow = true }
                    if phase3Result.abandoned { return }
                }
            } else {
                // ---------- Single-App Restore: Non-Full-Screen First, Then Full-Screen ----------
                for bundleID in groupedRecords.keys.sorted() {
                    guard self.displayChangeGeneration == generationAtStart else {
                        self.log("⏹️ Abandoning the restore of '\(snapshot.name)' — the displays changed while it was resolving windows", level: .moderate, type: .restore)
                        return
                    }
                    guard let appRecords = groupedRecords[bundleID] else { continue }
                    guard let app = updatedRunningApps.values.first(where: { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID }) else {
                        self.log("⏭️ Skipping '\(bundleID)' — app is not running", level: .verbose, type: .restore)
                        continue
                    }
                    if self.isAppAlreadyFullScreenOnTargetScreen(appRecords: appRecords, liveRecords: liveRecords) {
                        self.log("ℹ️ Skipping AX resolution & activation for '\(bundleID)' — already full-screen on target display", level: .verbose, type: .restore)
                        continue
                    }
                    let sortedRecords = appRecords.sorted { lhs, rhs in
                        let lhsFS = lhs.isNativeFullScreen || lhs.isFullScreenMode
                        let rhsFS = rhs.isNativeFullScreen || rhs.isFullScreenMode
                        return !lhsFS && rhsFS
                    }
                    let outcome = await self.resolveTargetsForApp(
                        bundleID: bundleID,
                        appRecords: sortedRecords,
                        app: app,
                        liveRecords: liveRecords,
                        allowActivateWhenEmpty: true,
                        requireFullScreenAXWindowIfAvailable: false,
                        allowBroadcastExtraWindows: true
                    )
                    recordResolutionOutcome(outcome, for: bundleID)
                }

                let orderedSingleTargets = resolvedTargets.sorted { lhs, rhs in
                    let lhsFS = lhs.record.isNativeFullScreen || lhs.record.isFullScreenMode
                    let rhsFS = rhs.record.isNativeFullScreen || rhs.record.isFullScreenMode
                    return !lhsFS && rhsFS
                }
                let singleResult = await self.applyResolvedTargets(
                    orderedSingleTargets,
                    snapshotName: snapshot.name,
                    generationAtStart: generationAtStart,
                    primaryScreenH: primaryScreenH,
                    animated: animated,
                    updatedRunningApps: updatedRunningApps,
                    displayRestoreToken: displayRestoreToken
                )
                restoredCount += singleResult.restoredCount
                if singleResult.didModifyAnyWindow { didModifyAnyWindow = true }
                if singleResult.abandoned { return }
            }

            // Build status-aware detail lines: ✓ = restored, ✗ = app was not
            // running, ↩︎ = the window this record describes no longer exists, so
            // nothing was written. That third case used to print as ✓, which
            // claimed a window had been restored when the restore had correctly
            // declined to touch anything.
            let details: [String] = records.map { record in
                if recordsWithoutAWindow.contains(record.id) {
                    return "↩︎ " + self.formatWindowDetail(record: record)
                }
                let isRunning = updatedRunningApps.values.contains(where: {
                    $0.bundleIdentifier == record.windowID.appBundleID ||
                    $0.localizedName == record.windowID.appBundleID
                })
                let marker = isRunning ? "✓ " : "✗ "
                return marker + self.formatWindowDetail(record: record)
            }

            let isLocked = self.isScreenLocked
            if isLocked && specificAppBundleID == nil {
                self.pendingUnlockAction = PendingUnlockRestoreAction(
                    snapshot: snapshot,
                    restoredCount: restoredCount,
                    totalCount: snapshot.records.count,
                    connectedDisplayNames: Array(self.pendingConnectedNames),
                    displayConnection: displayConnection,
                    // Carries the same barrier: without it a restore that ran
                    // against a locked screen queues a keystroke that fires
                    // minutes later at unlock, against `foregroundBundleID` nil.
                    shouldSendShortcut: self.store.refreshFrontmostOnFullRestore && !skipCommandSend
                )
                self.log("🔒 Layout restore completed while locked. Deferred notch overlay and shortcut queued for screen unlock.", level: .necessary, type: .restore)
            }

            if specificAppBundleID == nil {
                self.heldUntilShown = heldUntilShownByApp.isEmpty
                    ? nil
                    : (snapshot: snapshot, apps: heldUntilShownByApp)
            } else if let app = specificAppBundleID {
                var held = self.heldUntilShown ?? (snapshot: snapshot, apps: [:])
                held.apps[app] = heldUntilShownByApp[app]
                self.heldUntilShown = held.apps.isEmpty ? nil : held
            }

            if specificAppBundleID == nil {
                self.deferredRestore = deferredBundleIDs.isEmpty
                    ? nil
                    : (snapshot: snapshot, bundleIDs: deferredBundleIDs)
            } else if !deferredBundleIDs.isEmpty, var existing = self.deferredRestore {
                existing.bundleIDs.formUnion(deferredBundleIDs)
                self.deferredRestore = existing
            } else if deferredBundleIDs.isEmpty, let app = specificAppBundleID,
                      var existing = self.deferredRestore, existing.bundleIDs.contains(app) {
                existing.bundleIDs.remove(app)
                self.deferredRestore = existing.bundleIDs.isEmpty ? nil : existing
            }

            let deferredCount = deferredBundleIDs.isEmpty ? 0 : snapshot.records.filter {
                deferredBundleIDs.contains($0.windowID.appBundleID)
            }.count

            if specificAppBundleID == nil {
                // Finally, bring the user's preferred foreground app to the absolute front (if set and screen is unlocked)
                if !isLocked, let targetBundleID = snapshot.foregroundBundleID {
                    self.bringAppToFront(bundleID: targetBundleID)
                }

                self.log("Restoring layout for \(fp.readableName)", level: .necessary, type: .restore, details: details)
                self.statusMessage = "Restore complete"

                // A restore that finished behind the lock is recorded after its
                // post-unlock settlement. For an unlocked restore, decide against
                // the prior history before appending this layout ID.
                let helloPillEligibility: Bool?
                if isLocked {
                    helloPillEligibility = nil
                } else {
                    helloPillEligibility = self.evaluateAndRecordCompletedFullRestoreForWelcomePill(
                        layoutID: snapshot.id.uuidString
                    )
                }
                
                // `!skipCommandSend` is the barrier Netanel asked for on
                // discussion #12: an auto layout has no user-chosen
                // `foregroundBundleID` and no `commandExcludedBundleIDs`, so
                // there is no basis for sending a keystroke anywhere, and doing
                // so could refresh a form or toggle reader mode in whatever
                // happens to be focused. It was previously enforced only by the
                // allow-list inside `sendCommandToFrontmostAppAsync`, which
                // gives the right outcome for the wrong reason — the flag has to
                // be read on the path it is passed to.
                if !isLocked && self.store.refreshFrontmostOnFullRestore && !self.store.autoSaveEnabled && !skipCommandSend {
                    await self.sendCommandToFrontmostAppAsync(targetBundleID: snapshot.foregroundBundleID, snapshot: snapshot)
                }

                if showNotification {
                    didQueueRestoreNotification = true
                    if snapshot.isAutoSave {
                        let seconds = Date().timeIntervalSince(snapshot.updatedAt)
                        let ageStr: String = {
                            if seconds < 60 { return lz("just now") }
                            let f = DateComponentsFormatter()
                            f.unitsStyle = .full
                            f.maximumUnitCount = 1
                            f.allowedUnits = seconds < 3600
                                ? [.minute]
                                : (seconds <= AutoLayoutHeroCard.dayDisplayThreshold ? [.hour] : [.day])
                            let spelled = f.string(from: seconds) ?? ""
                            guard !spelled.isEmpty else { return lz("just now") }
                            return String(format: lz("%@ ago"), spelled)
                        }()
                        let count = snapshot.records.count
                        let format = count == 1 ? lz("Captured %@ · 1/1 window") : lz("Captured %@ · %d/%d windows")
                        var subtitle = count == 1 ? String(format: format, ageStr) : String(format: format, ageStr, restoredCount, count)
                        if deferredCount > 0 {
                            subtitle += " · \(deferredCount) \(lz("waiting for their Space"))"
                        }
                        self.deliverNotification(
                            type: .fullRestore,
                            title: lz("Auto Layout Restored"),
                            subtitle: subtitle,
                            triggerKey: triggerSubtitle,
                            layoutID: snapshot.id.uuidString,
                            displayConnection: displayConnection,
                            helloPillSubtitles: self.autoRestoreWelcomePillSubtitles(from: subtitle),
                            helloPillEligibility: helloPillEligibility
                        )
                    } else {
                        // Saying "23/23 windows" while ten of them were skipped is
                        // the part of this that was actually misleading. What is
                        // waiting, and what it is waiting for, both belong here.
                        let subtitle = self.layoutRestoreNotificationSubtitle(
                            snapshotName: snapshot.name,
                            restoredCount: restoredCount,
                            totalCount: snapshot.records.count,
                            deferredCount: deferredCount
                        )
                        self.deliverNotification(
                            type: .fullRestore,
                            title: lz("Layout Restored"),
                            subtitle: subtitle,
                            triggerKey: triggerSubtitle,
                            layoutID: snapshot.id.uuidString,
                            displayConnection: displayConnection,
                            helloPillSubtitles: self.layoutRestoreWelcomePillSubtitles(
                                snapshotName: snapshot.name,
                                restoredCount: restoredCount,
                                totalCount: snapshot.records.count,
                                deferredCount: deferredCount
                            ),
                            helloPillEligibility: helloPillEligibility
                        )
                    }
                }

                // Fire completion handler on MainActor immediately so UI is responsive
                if let completion = completion {
                    await MainActor.run {
                        completion()
                    }
                }

                var restoredBundleIDs = Set(records.map { $0.windowID.appBundleID })
                if let fg = snapshot.foregroundBundleID {
                    restoredBundleIDs.insert(fg)
                }
                self.lastFullRestoreBundleIDs = restoredBundleIDs
                self.lastFullRestoreTime = Date()

                // ---------- Per-App WindowServer Verification (Background) ----------
                // The live layout is built from CGWindowList, so it is the source of truth for the
                // frames that macOS has actually committed. Run verification and minor nudge corrections
                // quietly in the background so full restore never hangs waiting on Space transitions.
                //
                // The restore hold is handed over to this task rather than ending with
                // the placement pass. Verification runs up to twenty correction passes
                // and moves windows the whole time, so the desk is not an arrangement
                // yet. Measured 2026-09-04: the outer task released the hold when it
                // spawned this one, a capture landed 200ms later, and the four windows
                // still held for another Space were recorded at their old frames.
                restoresInFlight += 1
                invalidateCoordinatedShrinkBaseline()
                Task {
                    defer { self.restoresInFlight -= 1 }
                    self.log("🔎 Verifying each restored app against the live WindowServer layout...", level: .verbose, type: .restore)
                    func isFrameClose(to target: CGRect, current: CGRect, tolerance: CGFloat = 15.0) -> Bool {
                        abs(current.origin.x - target.origin.x) <= tolerance &&
                        abs(current.origin.y - target.origin.y) <= tolerance &&
                        abs(current.size.width - target.size.width) <= tolerance &&
                        abs(current.size.height - target.size.height) <= tolerance
                    }

                    func takeMatchingLiveRecord(
                        for record: WindowRecord,
                        from availableRecords: inout [WindowRecord]
                    ) -> WindowRecord? {
                        // Tier 1: Exact CGWindowID match
                        if let targetCGID = record.cgWindowID,
                           let cgidMatch = availableRecords.firstIndex(where: { $0.cgWindowID == targetCGID }) {
                            return availableRecords.remove(at: cgidMatch)
                        }

                        if !record.windowID.windowTitle.isEmpty,
                           let titleAndIndex = availableRecords.firstIndex(where: {
                               $0.windowID.windowTitle == record.windowID.windowTitle &&
                               $0.windowID.appWindowIndex == record.windowID.appWindowIndex
                           }) {
                            return availableRecords.remove(at: titleAndIndex)
                        }

                        if !record.windowID.windowTitle.isEmpty,
                           let titleMatch = availableRecords.firstIndex(where: {
                               $0.windowID.windowTitle == record.windowID.windowTitle
                           }) {
                            return availableRecords.remove(at: titleMatch)
                        }

                        if let indexMatch = availableRecords.firstIndex(where: {
                            $0.windowID.appWindowIndex == record.windowID.appWindowIndex
                        }) {
                            return availableRecords.remove(at: indexMatch)
                        }

                        // `appWindowIndex` is a position, not an identity, and a
                        // record that outlived a sibling window carries an index no
                        // live window answers to. Measured: after a restore skipped
                        // a record for a window that had closed, the surviving
                        // record was idx1 while the single live window enumerated as
                        // idx0. The branch above returned nil, the record was called
                        // a mismatch although accessibility had just reported it
                        // `already in place`, and the app was flagged and put through
                        // a four-second correction loop that re-applied the frame it
                        // already had.
                        //
                        // So fall back to the closest window by size, scored the way
                        // the restore's own size-and-aspect pass scores candidates,
                        // rather than declaring a mismatch because two counters
                        // disagree. Last resort by design: whenever a title or an
                        // index does identify a window, that still wins.
                        //
                        // This can only reduce false mismatches. A record paired
                        // this way still has its frame checked, so a window that is
                        // genuinely in the wrong place is still reported.
                        func sizeScore(_ a: CGSize, _ b: CGSize) -> CGFloat {
                            let aAspect = a.width / max(a.height, 1)
                            let bAspect = b.width / max(b.height, 1)
                            let areaA = a.width * a.height
                            let areaB = b.width * b.height
                            return abs(aAspect - bAspect) * 2.0
                                + abs(areaA - areaB) / max(areaB, 1)
                        }
                        if let closest = availableRecords.indices.min(by: {
                            sizeScore(availableRecords[$0].globalFrame.size, record.globalFrame.size)
                                < sizeScore(availableRecords[$1].globalFrame.size, record.globalFrame.size)
                        }) {
                            return availableRecords.remove(at: closest)
                        }

                        return nil
                    }

                    func mismatchedRecords(
                        for appRecords: [WindowRecord],
                        in liveLayout: [WindowRecord],
                        targetFramesByRecordID: [UUID: CGRect]
                    ) -> [WindowRecord] {
                        guard let appID = appRecords.first?.windowID.appBundleID else { return [] }
                        var availableLiveRecords = liveLayout.filter {
                            $0.windowID.appBundleID == appID
                        }
                        var mismatches: [WindowRecord] = []

                        for record in appRecords {
                            guard let liveRecord = takeMatchingLiveRecord(
                                for: record,
                                from: &availableLiveRecords
                            ) else {
                                mismatches.append(record)
                                continue
                            }

                            guard let targetFrame = targetFramesByRecordID[record.id] else {
                                mismatches.append(record)
                                continue
                            }
                            if !isFrameClose(to: targetFrame, current: liveRecord.globalFrame) {
                                mismatches.append(record)
                            }
                        }

                        return mismatches
                    }

                    // A held app is deferred, not wrong. Its windows are parked on
                    // another Space, so the restore never reached them and they are
                    // absent from `resolvedTargets`. Verifying them anyway marks the
                    // app mismatched, and the correction pass below then finds
                    // nothing to re-apply: the loop runs a full window capture per
                    // attempt until the deadline, writes nothing, and finishes by
                    // warning that apps failed which were deliberately deferred.
                    //
                    // Bundle-level is the right granularity here. A bundle only
                    // enters `deferredBundleIDs` when its accessibility window list
                    // came back empty, so none of its windows were reachable.
                    let verificationRecords = records.filter { record in
                        record.windowID.appBundleID != Bundle.main.bundleIdentifier &&
                        record.windowID.appBundleID != ownProcessName &&
                        !deferredBundleIDs.contains(record.windowID.appBundleID) &&
                        !recordsWithoutAWindow.contains(record.id) &&
                        !recordsHeldUntilShown.contains(record.id) &&
                        !record.isNativeFullScreen &&
                        !record.isFullScreenMode &&
                        updatedRunningApps.values.contains(where: {
                            $0.bundleIdentifier == record.windowID.appBundleID ||
                            $0.localizedName == record.windowID.appBundleID
                        })
                    }
                    var targetFramesByRecordID: [UUID: CGRect] = [:]
                    for record in verificationRecords {
                        targetFramesByRecordID[record.id] = self.calculateTargetFrame(for: record)
                    }
                    var verificationAppIDs: [String] = []
                    var seenVerificationAppIDs = Set<String>()
                    for record in verificationRecords where seenVerificationAppIDs.insert(record.windowID.appBundleID).inserted {
                        verificationAppIDs.append(record.windowID.appBundleID)
                    }

                    // Give WindowServer one quiet settling interval before the first check
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    let verificationDeadline = Date().addingTimeInterval(4)
                    var verificationAttempt = 0
                    var mismatchesByApp: [String: [WindowRecord]] = [:]

                    while true {
                        guard self.displayChangeGeneration == generationAtStart else {
                            self.log("⏹️ Abandoning verification of '\(snapshot.name)' — the displays changed", level: .moderate, type: .restore)
                            return
                        }
                        verificationAttempt += 1
                        let liveLayout = self.captureAllWindows(for: ScreenFingerprint.current(), silent: true)
                        mismatchesByApp = [:]
                        for appID in verificationAppIDs {
                            let appRecords = verificationRecords.filter {
                                $0.windowID.appBundleID == appID
                            }
                            guard !appRecords.isEmpty else { continue }
                            let appMismatches = mismatchedRecords(
                                for: appRecords,
                                in: liveLayout,
                                targetFramesByRecordID: targetFramesByRecordID
                            )
                            if !appMismatches.isEmpty {
                                mismatchesByApp[appID] = appMismatches
                            }
                        }

                        if mismatchesByApp.isEmpty {
                            self.log("✅ All apps verified by WindowServer after \(verificationAttempt) attempt(s).", level: .verbose, type: .restore)
                            break
                        }

                        if Date() >= verificationDeadline {
                            self.log("⚠️ Verification deadline reached with \(mismatchesByApp.count) app(s) still mismatched.", level: .moderate, type: .restore)
                            break
                        }

                        // Only the apps that are still wrong. Built from every
                        // verified app, a single stubborn window had the frame
                        // re-applied to all sixteen on each of seventeen passes
                        // — 272 accessibility writes to fix one. Re-applying to
                        // a window that is already correct is not merely wasted:
                        // it fights the user if they move something while the
                        // restore is still settling.
                        let correctionTargets = mismatchesByApp.keys.flatMap { appID in
                            resolvedTargets.filter { $0.record.windowID.appBundleID == appID }
                        }

                        self.log("🔧 Correction pass \(verificationAttempt): re-applying frame to \(correctionTargets.count) window(s)...", level: .verbose, type: .restore)
                        for target in correctionTargets {
                            let targetFrame = target.targetFrame
                            let axY = primaryScreenH - targetFrame.origin.y - targetFrame.height
                            var position = CGPoint(x: targetFrame.origin.x, y: axY)
                            var size = targetFrame.size
                            if let value = AXValueCreate(.cgPoint, &position) {
                                _ = AXUIElementSetAttributeValue(target.element, kAXPositionAttribute as CFString, value)
                            }
                            if let value = AXValueCreate(.cgSize, &size) {
                                _ = AXUIElementSetAttributeValue(target.element, kAXSizeAttribute as CFString, value)
                            }
                        }

                        try? await Task.sleep(nanoseconds: 150_000_000)
                    }

                    // Keep re-applying, with backoff, until it takes.
                    //
                    // After a display returns, an app re-asserts its own
                    // remembered frame and keeps doing so. Measured 2026-09-03:
                    // RMW placed two windows at 1280x720 and had them verified
                    // as placed, then twenty-one correction passes over four
                    // seconds lost to the app re-applying 1304x948 — the exact
                    // frame in its `NSWindow Frame` default. A single late retry
                    // at six seconds lost too. Several minutes later the same
                    // app accepted 1280x720 first time and held it.
                    //
                    // So the delay cannot be guessed. Retry with backoff and
                    // stop on success.
                    //
                    // Two guards, because a loop that re-applies frames is a
                    // loop that can fight the user. It stops the moment the
                    // window matches, and it stops if the window is somewhere
                    // that is neither the target nor the frame being fought —
                    // that is a person moving a window, and their placement wins.
                    if !mismatchesByApp.isEmpty {
                        let stubborn = mismatchesByApp.keys.flatMap { appID in
                            resolvedTargets.filter { $0.record.windowID.appBundleID == appID }
                        }
                        // An app can be mismatched while having no resolved
                        // target — it was skipped for having no windows, say.
                        // Reporting a retry for zero windows, and naming apps
                        // that are not in it, is a log line that lies.
                        guard !stubborn.isEmpty else { return }
                        let names = Set(stubborn.compactMap { $0.record.windowID.appBundleID })
                            .sorted().joined(separator: ", ")
                        self.log("⏳ \(stubborn.count) window(s) still contested; retrying with backoff: \(names)",
                                 level: .moderate, type: .restore)
                        // Nothing is recorded while this runs. The desk is not
                        // an arrangement yet — it is a disagreement between the
                        // layout and an app, and whichever frame happens to be
                        // in place when a capture lands would become the layout
                        // the next restore reproduces.
                        self.isSettlingContestedWindows = true
                        self.invalidateCoordinatedShrinkBaseline()
                        Task { [weak self] in
                            // Released on every path out, not just the end of the
                            // loop. The loop returns early the moment the last
                            // contested window takes its frame, which is the
                            // success case and the common one, and a hold left set
                            // there stops auto-save recording for the rest of the
                            // session.
                            defer { self?.isSettlingContestedWindows = false }
                            var contested = stubborn.map { (target: $0, wasAt: CGRect.null) }
                            var attempt = 0
                            for delay in Self.lateCorrectionDelays {
                                attempt += 1
                                try? await Task.sleep(nanoseconds: delay)
                                guard let self, !contested.isEmpty else { return }
                                guard self.displayChangeGeneration == generationAtStart else {
                                    self.log("⏹️ Dropping \(contested.count) contested window(s) of '\(snapshot.name)' — the displays changed", level: .moderate, type: .restore)
                                    return
                                }
                                // Nor behind the lock, where a write does not stick.
                                // Measured: a nudge ran eight seconds after the
                                // screen locked. The restore held for unlock, or
                                // the next display change, puts them back.
                                guard !self.isScreenLocked else {
                                    self.log("⏹️ Dropping \(contested.count) contested window(s) of '\(snapshot.name)' — the screen locked", level: .moderate, type: .restore)
                                    return
                                }
                                // Whether a changed frame can be read as a person's
                                // placement. It cannot while something else is moving
                                // windows: a display change that is still settling, and a
                                // restore held for another Space that fires when the user
                                // arrives there, both move windows for reasons that have
                                // nothing to do with the user's hand.
                                let othersAreMovingWindows = self.settlingDisplayFingerprint != nil
                                    || self.deferredRestoreCount > 0
                                var stillContested: [(target: ResolvedTarget, wasAt: CGRect)] = []
                                var settled = 0
                                var abandoned = 0
                                for entry in contested {
                                    let target = entry.target
                                    let wanted = target.targetFrame
                                    let axY = primaryScreenH - wanted.origin.y - wanted.height
                                    let live = Self.axFrame(of: target.element)

                                    if let live, Self.framesAgree(live, CGRect(x: wanted.origin.x, y: axY,
                                                                               width: wanted.width, height: wanted.height)) {
                                        settled += 1
                                        continue   // it took
                                    }
                                    if let live, !entry.wasAt.isNull, !othersAreMovingWindows,
                                       !Self.framesAgree(live, entry.wasAt) {
                                        self.log("↩︎ Leaving \(target.record.windowID.appName ?? "a window") where it was moved to.",
                                                 level: .verbose, type: .restore)
                                        abandoned += 1
                                        continue   // somebody moved it on purpose
                                    }

                                    if attempt == 1 {
                                        // A plain re-apply first. It is invisible,
                                        // and it is enough whenever the app has
                                        // simply finished re-asserting.
                                        var position = CGPoint(x: wanted.origin.x, y: axY)
                                        var size = wanted.size
                                        if let value = AXValueCreate(.cgPoint, &position) {
                                            _ = AXUIElementSetAttributeValue(target.element, kAXPositionAttribute as CFString, value)
                                        }
                                        if let value = AXValueCreate(.cgSize, &size) {
                                            _ = AXUIElementSetAttributeValue(target.element, kAXSizeAttribute as CFString, value)
                                        }
                                        if let value = AXValueCreate(.cgPoint, &position) {
                                            _ = AXUIElementSetAttributeValue(target.element, kAXPositionAttribute as CFString, value)
                                        }
                                    } else {
                                        self.log("↪︎ Nudging \(target.record.windowID.appName ?? "a window") via another display",
                                                 level: .verbose, type: .restore)
                                        await Self.nudgeViaAnotherDisplay(target.element,
                                                                          target: wanted,
                                                                          primaryScreenH: primaryScreenH)
                                    }
                                    stillContested.append((target: target, wasAt: live ?? entry.wasAt))
                                }
                                if settled > 0 {
                                    self.log("✅ \(settled) contested window(s) settled into place.",
                                             level: .moderate, type: .restore)
                                }
                                if abandoned > 0 {
                                    self.log("↩︎ \(abandoned) window(s) left where they had been moved to.",
                                             level: .moderate, type: .restore)
                                }
                                contested = stillContested
                            }
                            if let self, !contested.isEmpty {
                                self.log("⚠️ \(contested.count) window(s) kept their own frame; the app is overriding the layout.",
                                         level: .moderate, type: .restore)
                            }
                        }
                    }

                    for appID in verificationAppIDs {
                        if mismatchesByApp[appID] != nil {
                            self.log("⚠️ \(appID) could not be fully verified by WindowServer.", level: .moderate, type: .restore)
                        } else {
                            self.log("✅ \(appID) verified by WindowServer.", level: .verbose, type: .restore)
                        }
                    }

                    if !isAppLaunch {
                        didScheduleSettlingReset = true
                        let fp = ScreenFingerprint.current()
                        let settled = self.captureAllWindows(for: fp, silent: true)
                        self.liveRecords = settled
                        self.axEventDebounceTask?.cancel()
                        self.isAXFlushScheduled = false
                        self.restoreSettlingTask?.cancel()
                        self.restoreSettlingTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            guard !Task.isCancelled else { return }
                            self?.isSettlingRestoredLayout = false
                        }
                    }
                }
            } else {
                // ---------- Single-App Restore Path ----------
                var singleRestoreVerified: Bool? = nil
                var singleRestoreUnverifiedCount = 0
                let targetTargets = resolvedTargets.filter {
                    !$0.record.isNativeFullScreen && !$0.record.isFullScreenMode
                }
                let nonVerifiableRecordCount = resolvedTargets.count - targetTargets.count

                func isTargetInPlace(_ target: ResolvedTarget) -> Bool {
                    guard let current = self.getCurrentFrame(of: target.element) else { return false }
                    let axX = target.targetFrame.origin.x
                    let axY = primaryScreenH - target.targetFrame.origin.y - target.targetFrame.height
                    let axTargetFrame = CGRect(x: axX, y: axY, width: target.targetFrame.width, height: target.targetFrame.height)
                    let tolerance: CGFloat = 3.0
                    return abs(current.origin.x - axTargetFrame.origin.x) <= tolerance &&
                           abs(current.origin.y - axTargetFrame.origin.y) <= tolerance &&
                           abs(current.width - axTargetFrame.width) <= tolerance &&
                           abs(current.height - axTargetFrame.height) <= tolerance
                }

                let verificationDeadline = Date().addingTimeInterval(3)
                var verificationAttempt = 0

                while Date() < verificationDeadline && verificationAttempt < 15 {
                    verificationAttempt += 1
                    try? await Task.sleep(nanoseconds: 80_000_000) // 80ms
                    if let displayRestoreToken,
                       !self.validateDisplayRestore(displayRestoreToken, stage: "single-app restore verification") {
                        return
                    }

                    let mismatchedTargets = targetTargets.filter { !isTargetInPlace($0) }

                    if mismatchedTargets.isEmpty && nonVerifiableRecordCount == 0 {
                        singleRestoreVerified = true
                        self.log(
                            "✅ Single-app restore verified by WindowServer after \(verificationAttempt) attempt(s).",
                            level: .verbose,
                            type: .restore
                        )
                        break
                    }

                    if mismatchedTargets.isEmpty {
                        singleRestoreUnverifiedCount = nonVerifiableRecordCount
                        break
                    }

                    singleRestoreUnverifiedCount = mismatchedTargets.count + nonVerifiableRecordCount
                    self.log(
                        "⚠️ WindowServer single-app check \(verificationAttempt): \(singleRestoreUnverifiedCount) window(s) not yet confirmed.",
                        level: .verbose,
                        type: .restore
                    )

                    for targetItem in mismatchedTargets {
                        if let displayRestoreToken,
                           !self.validateDisplayRestore(displayRestoreToken, stage: "single-app restore correction") {
                            return
                        }
                        let targetFrame = targetItem.targetFrame
                        let liveRecord = targetItem.liveRecord
                        _ = await self.restoreViaAX(
                            win: targetItem.element,
                            record: targetItem.record,
                            targetFrame: targetFrame,
                            primaryScreenH: primaryScreenH,
                            liveRecord: liveRecord,
                            animated: false,
                            displayRestoreToken: displayRestoreToken
                        )
                        if let displayRestoreToken,
                           !self.validateDisplayRestore(displayRestoreToken, stage: "after single-app restore correction") {
                            return
                        }
                    }
                }

                if singleRestoreVerified != true {
                    singleRestoreVerified = false
                    self.log(
                        "⚠️ Single-app restore could not be fully verified by WindowServer (\(singleRestoreUnverifiedCount) window(s)).",
                        level: .moderate,
                        type: .restore
                    )
                }

                self.log("Restored \(resolvedTargets.count) window(s) for \(specificAppBundleID!)", level: .necessary, type: .restore, details: details)
                if singleRestoreVerified == false {
                    self.statusMessage = lz("Restore needs attention")
                }
                
                if !isLocked && self.store.refreshFrontmostOnSingleRestore && !skipCommandSend {
                    var delay = isAppLaunch ? self.store.singleAppCommandDelay : 0.05
                    if isAppLaunch {
                        let runningApps = NSWorkspace.shared.runningApplications
                        let targetApp = runningApps.first(where: { $0.bundleIdentifier == specificAppBundleID || $0.localizedName == specificAppBundleID })
                        let isWeb = WebAppDetector.shared.isWebApp(
                            bundleID: specificAppBundleID,
                            appURL: targetApp?.bundleURL,
                            processIdentifier: targetApp?.processIdentifier,
                            customIDs: self.store.customWebAppBundleIDs
                        )
                        if isWeb {
                            let extra = self.store.webAppLaunchCommandDelay
                            delay += extra
                            self.log("🌐 Detected web app '\(targetApp?.localizedName ?? specificAppBundleID!)' — adding +\(String(format: "%.1f", extra))s delay (total \(String(format: "%.1f", delay))s) before ⌘⇧R", level: .necessary, type: .restore)
                        }
                    }
                    await self.sendCommandToFrontmostAppAsync(targetBundleID: specificAppBundleID, snapshot: snapshot, delayOverride: delay)
                }

                if showNotification {
                    let appName = records.first?.windowID.appName ?? specificAppBundleID ?? "App"
                    let isQuiet = wasAlreadyInPlace && !didModifyAnyWindow && self.store.quietSingleRestoreWhenInPlace
                    let notifTitle = isQuiet ? lz("Already In Place") : "\(appName) \(lz("Restored"))"
                    // For the quiet "already in place" compact notch, only pass the raw trigger key
                    // (e.g. "⇪⇪" or "fn") as the subtitle — never append the app name, because
                    // the compact pill badge has no room and the icon already identifies the app.
                    let notifSubtitle = isQuiet ? (triggerSubtitle ?? "") : (triggerSubtitle ?? "")

                    self.deliverNotification(
                        type: .singleRestore,
                        title: notifTitle,
                        subtitle: notifSubtitle,
                        isCompact: true,
                        bundleID: specificAppBundleID,
                        triggerKey: triggerSubtitle,
                        silent: isQuiet
                    )
                    // Brief pause so the icon drop animation is visible before the menu opens
                    try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
                }

                if let completion = completion {
                    await MainActor.run {
                        completion()
                    }
                }

                if !isAppLaunch {
                    didScheduleSettlingReset = true
                    let fp = ScreenFingerprint.current()
                    let settled = self.captureAllWindows(for: fp, silent: true)
                    self.liveRecords = settled
                    self.axEventDebounceTask?.cancel()
                    self.isAXFlushScheduled = false
                    self.restoreSettlingTask?.cancel()
                    self.restoreSettlingTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        guard !Task.isCancelled else { return }
                        self?.isSettlingRestoredLayout = false
                    }
                }
            }
        }
    }

    // MARK: - AX restore (must be called from @MainActor context)

    private func resolveAXWindow(for record: WindowRecord, runningApps: [NSRunningApplication]) async -> AXUIElement? {
        let appName = record.windowID.appBundleID
        guard let app = runningApps.first(where: { $0.bundleIdentifier == appName || $0.localizedName == appName }) else {
            return nil
        }
        
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var windowsRef: CFTypeRef?
        var wins: [AXUIElement] = []
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let foundWins = windowsRef as? [AXUIElement] {
            wins = foundWins
        }
        
        if wins.isEmpty {
            // Try to activate the app (sometimes required for AX to work reliably / report windows)
            app.activate()
            // Retry a few times with a small delay, as some apps take a moment to report windows after activation
            for _ in 1...3 {
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
                if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                   let foundWins = windowsRef as? [AXUIElement], !foundWins.isEmpty {
                    wins = foundWins
                    break
                }
            }
        }
        
        if wins.isEmpty {
            if AXUIElementCopyAttributeValue(axApp, kAXChildrenAttribute as CFString, &windowsRef) == .success,
               let children = windowsRef as? [AXUIElement] {
                wins = children.filter { child in
                    var roleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
                       let role = roleRef as? String {
                        if role == kAXWindowRole { return true }
                        
                        // Check subroles for non-standard windows (common in media players)
                        var subroleRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(child, kAXSubroleAttribute as CFString, &subroleRef) == .success,
                           let subrole = subroleRef as? String {
                            return subrole == kAXStandardWindowSubrole || 
                                   subrole == kAXFloatingWindowSubrole || 
                                   subrole == kAXDialogSubrole
                        }
                    }
                    return false
                }
            }
        }
        
        guard !wins.isEmpty else { return nil }

        // Match by title first; if title changed or not found, fall back to window index or first window
        if !record.windowID.windowTitle.isEmpty {
            return wins.first { w in
                var tv: CFTypeRef?
                guard AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tv) == .success,
                      let t = tv as? String else { return false }
                return t == record.windowID.windowTitle
            } ?? wins.first { w in
                var tv: CFTypeRef?
                guard AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tv) == .success,
                      let t = tv as? String else { return false }
                return t.contains(record.windowID.windowTitle) || record.windowID.windowTitle.contains(t)
            } ?? (record.windowID.appWindowIndex < wins.count ? wins[record.windowID.appWindowIndex] : wins.first)
        } else {
            let idx = record.windowID.appWindowIndex
            return idx < wins.count ? wins[idx] : wins.first
        }
    }

    nonisolated private func getCurrentFrame(of element: AXUIElement) -> CGRect? {
        var positionValueRef: AnyObject?
        var sizeValueRef: AnyObject?
        var position = CGPoint.zero
        var size = CGSize.zero
        
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValueRef) == .success,
              let positionValue = axValue(positionValueRef),
              AXValueGetValue(positionValue, .cgPoint, &position) else {
            return nil
        }
        
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValueRef) == .success,
              let sizeValue = axValue(sizeValueRef),
              AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }
        
        return CGRect(origin: position, size: size)
    }

    private func restoreViaAX(
        win: AXUIElement,
        record: WindowRecord,
        targetFrame: CGRect,
        primaryScreenH: CGFloat,
        liveRecord: WindowRecord?,
        animated: Bool = true,
        displayRestoreToken: DisplayRestoreToken? = nil
    ) async -> (success: Bool, didModify: Bool) {
        let appName = record.windowID.appBundleID
        var didModify = false

        func displayRestoreIsCurrent(_ stage: String) -> Bool {
            guard let displayRestoreToken else { return true }
            return validateDisplayRestore(displayRestoreToken, stage: stage)
        }

        guard displayRestoreIsCurrent("AX restore entry") else {
            return (success: false, didModify: false)
        }

        // CG/AX coords: origin = top-left of primary screen
        let axX = targetFrame.origin.x
        let axY = primaryScreenH - targetFrame.origin.y - targetFrame.height  // AppKit → CG Y flip
        let axW = targetFrame.width
        let axH = targetFrame.height

        func isFrameClose(to target: CGRect, current: CGRect, tolerance: CGFloat = 2.0) -> Bool {
            abs(current.origin.x - target.origin.x) <= tolerance &&
            abs(current.origin.y - target.origin.y) <= tolerance &&
            abs(current.size.width - target.size.width) <= tolerance &&
            abs(current.size.height - target.size.height) <= tolerance
        }

        guard hasAccessibilityPermission else {
            log("AX ❌ no permission for '\(appName)' — will fall back to osascript", level: .verbose)
            return (success: false, didModify: false)
        }

        var isAlreadyFullScreen = false
        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
           let fsVal = fsRef as? Bool {
            isAlreadyFullScreen = fsVal
        }

        let wantsFullScreen = record.isNativeFullScreen || record.isFullScreenMode
        let isLiveFS = (liveRecord?.isNativeFullScreen ?? false) || (liveRecord?.isFullScreenMode ?? false)
        let currentlyFullScreen = isAlreadyFullScreen || isLiveFS

        // Determine if we need to change screens for a full-screen window
        var needsScreenChangeForFullScreen = false
        if wantsFullScreen && currentlyFullScreen {
            if let liveScreen = liveRecord?.screenName, let targetScreenName = record.screenName {
                if liveScreen != targetScreenName {
                    needsScreenChangeForFullScreen = true
                }
            } else {
                // Fallback to coordinate check if screenName info isn't available
                var positionValueRef: AnyObject?
                var position = CGPoint.zero
                if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &positionValueRef) == .success,
                   let positionValue = axValue(positionValueRef) {
                    AXValueGetValue(positionValue, .cgPoint, &position)
                }
                
                let screens = NSScreen.screens
                let primaryScreen = screens.first
                let primaryHeight = primaryScreen?.frame.height ?? 0
                
                func axFrame(for screen: NSScreen) -> CGRect {
                    return CGRect(
                        x: screen.frame.origin.x,
                        y: primaryHeight - screen.frame.origin.y - screen.frame.size.height,
                        width: screen.frame.size.width,
                        height: screen.frame.size.height
                    )
                }
                
                let currentScreen = screens.first { screen in
                    axFrame(for: screen).contains(position)
                } ?? screens.first
                
                let targetMidPoint = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
                let targetScreen = screens.first { $0.frame.contains(targetMidPoint) } ?? screens.first
                
                if currentScreen != targetScreen {
                    needsScreenChangeForFullScreen = true
                }
            }
        }

        // Case 1: App is already full screen on the correct screen and wants full screen -> leave untouched!
        if wantsFullScreen && currentlyFullScreen && !needsScreenChangeForFullScreen {
            log("AX ✅ '\(appName)' already full-screen on target display", level: .verbose)
            return (success: true, didModify: false)
        }

        var activeWin = win

        // Case 2: Target layout wants normal/windowed mode but window is currently full-screen, OR
        // target layout wants full-screen but window is currently on a DIFFERENT monitor -> exit full screen first
        if currentlyFullScreen && (!wantsFullScreen || needsScreenChangeForFullScreen) {
            log("ℹ️ Restore: '\(appName)' → exiting Full Screen first to change screens or layout", level: .verbose, type: .restore)
            guard displayRestoreIsCurrent("before exiting full screen") else {
                return (success: false, didModify: didModify)
            }
            _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            didModify = true
            
            // Wait up to 500ms, retrying the exit command if the window manager ignores it
            var exited = false
            for _ in 1...5 {
                for _ in 1...10 { // 100ms wait per attempt
                    try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
                    guard displayRestoreIsCurrent("while exiting full screen") else {
                        return (success: false, didModify: didModify)
                    }
                    var fsCheckRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsCheckRef) == .success,
                       let val = fsCheckRef as? Bool, !val {
                        exited = true
                        break
                    }
                }
                if exited { break }
                // Re-send exit command in case it was ignored or missed during space transitions
                guard displayRestoreIsCurrent("retrying full-screen exit") else {
                    return (success: false, didModify: didModify)
                }
                _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            }
            
            if exited {
                try? await Task.sleep(nanoseconds: 800_000_000) // 800ms settle delay
                guard displayRestoreIsCurrent("after full-screen exit settle") else {
                    return (success: false, didModify: didModify)
                }
                for _ in 1...12 {
                    if WindowSpaces.isCurrentSpaceDesktop() { break }
                    try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
                    guard displayRestoreIsCurrent("waiting for Desktop after full-screen exit") else {
                        return (success: false, didModify: didModify)
                    }
                }
            } else {
                log("⚠️ Restore: '\(appName)' failed to exit full screen programmatically", level: .moderate, type: .restore)
            }

            // Re-resolve the AXUIElement to ensure the reference is fresh and valid after the space transition
            let runningAppsArray = Array(NSWorkspace.shared.runningApplications)
            let freshWin = await self.resolveAXWindow(for: record, runningApps: runningAppsArray)
            guard displayRestoreIsCurrent("after re-resolving window") else {
                return (success: false, didModify: didModify)
            }
            if let freshWin {
                activeWin = freshWin
                log("🔄 Re-resolved fresh AXUIElement for '\(appName)' after exiting Full Screen", level: .verbose, type: .restore)
            }
        }

        // Case 3: Target layout wants full-screen (and window was either not full screen or moved from another monitor)
        if wantsFullScreen {
            didModify = true

            // 1. Move window to the target screen
            var pos = CGPoint(x: axX, y: axY)
            if let v = AXValueCreate(.cgPoint, &pos) {
                guard displayRestoreIsCurrent("moving full-screen window to target display") else {
                    return (success: false, didModify: didModify)
                }
                _ = AXUIElementSetAttributeValue(activeWin, kAXPositionAttribute as CFString, v)
            }
            
            // 2. Set size to fill screen bounds on the destination screen FIRST
            var sz = CGSize(width: axW, height: axH)
            if let v = AXValueCreate(.cgSize, &sz) {
                guard displayRestoreIsCurrent("sizing full-screen window on target display") else {
                    return (success: false, didModify: didModify)
                }
                _ = AXUIElementSetAttributeValue(activeWin, kAXSizeAttribute as CFString, v)
            }
            if let v = AXValueCreate(.cgPoint, &pos) {
                guard displayRestoreIsCurrent("confirming full-screen window position") else {
                    return (success: false, didModify: didModify)
                }
                _ = AXUIElementSetAttributeValue(activeWin, kAXPositionAttribute as CFString, v)
            }

            // 3. Wait briefly and confirm window arrived on target screen coordinates
            for _ in 1...10 {
                if let current = getCurrentFrame(of: activeWin),
                   abs(current.origin.x - axX) <= 150 && abs(current.origin.y - axY) <= 150 {
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard displayRestoreIsCurrent("waiting for full-screen window placement") else {
                    return (success: false, didModify: didModify)
                }
            }

            // 4. Trigger native full screen if native full-screen is requested
            if record.isNativeFullScreen {
                let runningAppsArray = NSWorkspace.shared.runningApplications
                if let targetApp = runningAppsArray.first(where: { $0.bundleIdentifier == appName || $0.localizedName == appName }) {
                    guard displayRestoreIsCurrent("activating full-screen app") else {
                        return (success: false, didModify: didModify)
                    }
                    targetApp.activate()
                }
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms settle

                guard displayRestoreIsCurrent("entering full screen") else {
                    return (success: false, didModify: didModify)
                }
                let fsErr = AXUIElementSetAttributeValue(activeWin, "AXFullScreen" as CFString, kCFBooleanTrue)
                if fsErr == .success {
                    log("✅ Restore: '\(appName)' → entering Full Screen on target display", level: .verbose, type: .restore)
                    return (success: true, didModify: true)
                } else {
                    log("ℹ️ Restore: '\(appName)' — native full-screen unsupported, kept at filled screen bounds", level: .verbose, type: .restore)
                    return (success: true, didModify: true)
                }
            } else {
                return (success: true, didModify: true)
            }
        }

        let axTargetFrame = CGRect(x: axX, y: axY, width: axW, height: axH)
        var targetSize = CGSize(width: axW, height: axH)
        var targetPos = CGPoint(x: axX, y: axY)

        // Check if window is already in exact position and size
        if let cur = getCurrentFrame(of: activeWin), isFrameClose(to: axTargetFrame, current: cur, tolerance: 2.0) {
            log("AX ✅ '\(appName)' already in place at (\(axX.clampedInt), \(axY.clampedInt)) \(axW.clampedInt)×\(axH.clampedInt)", level: .verbose)
            return (success: true, didModify: didModify)
        }

        didModify = true

        // 1. Identify current screen and target screen to determine optimal resize order
        let screens = NSScreen.screens
        let currentFrame = getCurrentFrame(of: activeWin)
        let currentScreen: NSScreen?
        if let cur = currentFrame {
            let curMid = CGPoint(x: cur.midX, y: primaryScreenH - cur.midY)
            currentScreen = screens.first { $0.frame.contains(curMid) } ?? screens.first
        } else {
            currentScreen = screens.first
        }
        
        let targetMid = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        let targetScreen = screens.first { $0.frame.contains(targetMid) } ?? screens.first

        let currentScreenArea = (currentScreen?.frame.width ?? 1920) * (currentScreen?.frame.height ?? 1080)
        let targetScreenArea = (targetScreen?.frame.width ?? 1920) * (targetScreen?.frame.height ?? 1080)
        let isMovingToSmallerScreen = targetScreen != currentScreen && targetScreenArea < currentScreenArea

        if isMovingToSmallerScreen {
            // Target monitor is smaller: pre-shrink first so window can freely move into target monitor bounds
            let maxAllowedW = min(axW, (targetScreen?.visibleFrame.width ?? axW))
            let maxAllowedH = min(axH, (targetScreen?.visibleFrame.height ?? axH))
            var preShrinkSize = CGSize(width: maxAllowedW, height: maxAllowedH)
            if let v = AXValueCreate(.cgSize, &preShrinkSize) {
                guard displayRestoreIsCurrent("pre-shrinking window for target display") else {
                    return (success: false, didModify: didModify)
                }
                _ = AXUIElementSetAttributeValue(activeWin, kAXSizeAttribute as CFString, v)
            }
            // Move to target position
            if let v = AXValueCreate(.cgPoint, &targetPos) {
                guard displayRestoreIsCurrent("moving window to target display") else {
                    return (success: false, didModify: didModify)
                }
                let e = AXUIElementSetAttributeValue(activeWin, kAXPositionAttribute as CFString, v)
                if e != .success { log("AX ⚠️ '\(appName)' set-position error \(e.rawValue)", level: .verbose) }
            }
            // Apply exact target size
            if let v = AXValueCreate(.cgSize, &targetSize) {
                guard displayRestoreIsCurrent("sizing window on target display") else {
                    return (success: false, didModify: didModify)
                }
                let e = AXUIElementSetAttributeValue(activeWin, kAXSizeAttribute as CFString, v)
                if e != .success { log("AX ⚠️ '\(appName)' set-size error \(e.rawValue)", level: .verbose) }
            }
        } else {
            // Same monitor or moving to larger monitor: Position FIRST, then Size!
            // Move to target position
            if let v = AXValueCreate(.cgPoint, &targetPos) {
                guard displayRestoreIsCurrent("moving window to saved position") else {
                    return (success: false, didModify: didModify)
                }
                let e = AXUIElementSetAttributeValue(activeWin, kAXPositionAttribute as CFString, v)
                if e != .success { log("AX ⚠️ '\(appName)' set-position error \(e.rawValue)", level: .verbose) }
            }
            // Apply exact target size
            if let v = AXValueCreate(.cgSize, &targetSize) {
                guard displayRestoreIsCurrent("sizing window at saved position") else {
                    return (success: false, didModify: didModify)
                }
                let e = AXUIElementSetAttributeValue(activeWin, kAXSizeAttribute as CFString, v)
                if e != .success { log("AX ⚠️ '\(appName)' set-size error \(e.rawValue)", level: .verbose) }
            }
        }

        // Double-check verification loop (up to 3 passes)
        for _ in 1...3 {
            try? await Task.sleep(nanoseconds: 30_000_000) // 30ms
            guard displayRestoreIsCurrent("verifying window placement") else {
                return (success: false, didModify: didModify)
            }
            if let current = getCurrentFrame(of: activeWin) {
                if isFrameClose(to: axTargetFrame, current: current, tolerance: 2.0) {
                    break
                }
                // Discrepancy detected: re-apply position & size
                if let v = AXValueCreate(.cgPoint, &targetPos) {
                    guard displayRestoreIsCurrent("correcting window position") else {
                        return (success: false, didModify: didModify)
                    }
                    _ = AXUIElementSetAttributeValue(activeWin, kAXPositionAttribute as CFString, v)
                }
                if let v = AXValueCreate(.cgSize, &targetSize) {
                    guard displayRestoreIsCurrent("correcting window size") else {
                        return (success: false, didModify: didModify)
                    }
                    _ = AXUIElementSetAttributeValue(activeWin, kAXSizeAttribute as CFString, v)
                }
            }
        }

        log("AX ✅ '\(appName)' final frame → (\(axX.clampedInt), \(axY.clampedInt)) \(axW.clampedInt)×\(axH.clampedInt)", level: .verbose)
        return (success: true, didModify: true)
    }

    // MARK: - osascript fallback (nonisolated — safe on any thread)

    nonisolated private func restoreViaOsascript(record: WindowRecord, targetFrame: CGRect, primaryScreenH: CGFloat) async -> Bool {
        let appName = record.windowID.appBundleID
        let x       = targetFrame.origin.x.clampedInt
        let y       = (primaryScreenH - targetFrame.origin.y - targetFrame.height).clampedInt
        let right   = x + targetFrame.width.clampedInt
        let bottom  = y + targetFrame.height.clampedInt
        let title   = record.windowID.windowTitle

        var script = ""
        
        // Window bounds setting part
        if title.isEmpty {
            script += """
            try
                tell application id "\(appName)"
                    set bounds of front window to {\(x), \(y), \(right), \(bottom)}
                end tell
            end try
            """
        } else {
            let safeTitle = title.replacingOccurrences(of: "\"", with: "\\\"")
            script += """
            try
                tell application id "\(appName)"
                    try
                        set bounds of window "\(safeTitle)" to {\(x), \(y), \(right), \(bottom)}
                    on error
                        set bounds of front window to {\(x), \(y), \(right), \(bottom)}
                    end try
                end tell
            end try
            """
        }

        // Full-screen part (System Events fallback)
        if record.isNativeFullScreen || record.isFullScreenMode {
            script += """
            
            tell application "System Events"
                try
                    set value of attribute "AXFullScreen" of (first window of (first process whose bundle identifier is "\(appName)")) to true
                end try
            end tell
            """
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError  = pipe

        do {
            try proc.run()
            proc.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let success = proc.terminationStatus == 0
            await MainActor.run { [weak self] in
                if success {
                    self?.log("osascript ✅ '\(appName)' → (\(x), \(y)) \(right - x)×\(bottom - y)", level: .verbose)
                } else {
                    self?.log("osascript ❌ '\(appName)': \(output.isEmpty ? "unknown error" : output)", level: .verbose)
                }
            }
            return success
        } catch {
            await MainActor.run { [weak self] in
                self?.log("osascript ❌ could not launch for '\(appName)': \(error)", level: .verbose)
            }
            return false
        }
    }

    /// Calculates the final intended frame for a window based on user preferences.
    /// Returns a frame adjusted for the specific screen's visible area (clamped to avoid being hidden under the menu bar or dock).
    private func calculateTargetFrame(for record: WindowRecord) -> CGRect {
        let f = record.globalFrame
        
        // Find which screen this window primarily lives on
        guard let screen = NSScreen.screens.max(by: { $0.frame.intersection(f).area < $1.frame.intersection(f).area }) ?? NSScreen.main else {
            return f
        }

        // A window is allowed to hang over an edge, and people park them that
        // way deliberately. Clamping every restore into visibleFrame meant a
        // window saved at x=900 with width 708 on a 1512pt display came back at
        // x=804 — the exact 96pt it was overhanging. Worse, the next capture
        // recorded 804, so one restore rewrote the arrangement for good.
        //
        // The clamp is here for a different case: a layout captured on a display
        // that is now smaller, or gone. So it belongs behind a test for that. If
        // the display this window was captured on is still present with the same
        // frame, the saved geometry was reachable then and is reachable now, UNLESS
        // it was captured far off-screen due to a Space-switching animation or unplug artifact.
        if let savedScreen = record.screenFrame, savedScreen == screen.frame {
            let isOffscreenArtifact = f.origin.x < screen.frame.minX - 50 ||
                                      f.origin.y < screen.frame.minY - 50 ||
                                      f.origin.x > screen.frame.maxX - 50
            if !isOffscreenArtifact {
                return f
            }
        }

        let vf = screen.visibleFrame
        
        // Preserve exact saved width and height (only capped if window is physically larger than visible screen)
        let targetW = min(f.width, vf.width)
        let targetH = min(f.height, vf.height)
        
        // Clamp origin so the entire window fits inside visibleFrame without mutating dimensions
        let targetX = min(max(f.origin.x, vf.minX), max(vf.minX, vf.maxX - targetW))
        let targetY = min(max(f.origin.y, vf.minY), max(vf.minY, vf.maxY - targetH))
        
        return CGRect(x: targetX, y: targetY, width: targetW, height: targetH)
    }

    // MARK: - AX Observer Event-Driven Tracking

    /// Registers AX observers for all currently-running user apps and does an initial capture in the background.
    private func startAXObservers() {
        Task { @MainActor in
            let apps = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular || $0.activationPolicy == .accessory
            }
            for app in apps {
                self.attachAXObserver(to: app)
            }
            // One initial capture to populate liveRecords once observers are configured.
            // It runs on a worker queue because AX IPC can take several seconds
            // while macOS is bringing WindowServer and login apps online.
            self.startInitialWindowServerCapture()
        }
    }

    /// Captures the first live layout away from the main actor. The initial
    /// capture is the expensive one: it may query many applications through
    /// Accessibility, and blocking the main actor makes macOS show its beach
    /// ball even though the SwiftUI window has already been displayed.
    private func startInitialWindowServerCapture() {
        guard !isLiveLayoutServerReady, !initialWindowServerCaptureInFlight else { return }

        initialWindowServerCaptureInFlight = true
        let fingerprint = ScreenFingerprint.current()
        let lastKnownWindows = self.lastKnownWindows
        let cachedAXWindowsByPID = self.cachedAXWindowsByPID
        let lastCGWindowsByPID = self.lastCGWindowsByPID

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, self.isTracking else {
                self?.initialWindowServerCaptureInFlight = false
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let result = WindowManager.captureAllWindowsOffMain(
                    for: fingerprint,
                    lastKnownWindows: lastKnownWindows,
                    cachedAXWindowsByPID: cachedAXWindowsByPID,
                    lastCGWindowsByPID: lastCGWindowsByPID,
                    silent: true,
                    logger: nil
                )

                DispatchQueue.main.async { [self] in
                    self.initialWindowServerCaptureInFlight = false

                    guard self.isTracking, !self.isLiveLayoutServerReady else { return }

                    // If the display configuration changed while the worker was
                    // scanning, discard the stale result and scan the new setup.
                    guard ScreenFingerprint.current().key == fingerprint.key else {
                        self.startInitialWindowServerCapture()
                        return
                    }

                    self.cachedAXWindowsByPID = result.cachedAXWindowsByPID
                    self.lastCGWindowsByPID = result.lastCGWindowsByPID
                    let geometry = self.cgGeometrySignature()
                    self.lastGeometrySignature = geometry
                    self.updateCoordinatedShrinkDetector(with: geometry)
                    self.commitCoordinatedShrinkBaseline(using: geometry, for: result.records)
                    if self.store.autoSaveEnabled
                        && !self.isHandlingDisplayChange
                        && !self.isHandlingSpaceChange
                        && !self.isFocusedOnNonDesktopSpace
                        && !self.isSettlingContestedWindows
                        && !self.isSettlingRestoredLayout
                        && !self.isRestoreInFlight {
                        self.updateAutoLayoutWindowTracking(with: result.records,
                                                           screenKey: fingerprint.key,
                                                           readableScreenKey: fingerprint.readableName)
                    }
                    let layoutChanged = self.liveLayoutChanged(from: self.liveRecords, to: result.records)
                    if layoutChanged && !self.isRestoreInFlight && !self.isFocusedOnNonDesktopSpace {
                        self.liveRecords = result.records
                    }
                    if !self.isRestoreInFlight {
                        for record in result.records {
                            self.lastKnownWindows[record.windowID] = (record.globalFrame, record.id)
                        }
                    }

                    self.markWindowServerReady()
                    if layoutChanged {
                        self.log("Live layout updated (\(result.records.count) windows)", level: .verbose, type: .autoSave)
                    }
                    self.triggerLaunchRestoreIfNeeded()

                    if layoutChanged && self.store.autoSaveEnabled {
                        if let suppressionReason = self.currentAutoSaveSuppressionReason() {
                            self.logAutoSaveSuppressionIfNeeded(suppressionReason)
                        } else {
                            self.lastAutoSaveSuppressionReason = nil
                            self.autoSaveStore?.record(
                                records: self.holdingHeldWindows(result.records, screenKey: fingerprint.key),
                                screenKey: fingerprint.key,
                                readableScreenKey: fingerprint.readableName
                            )
                        }
                    }
                }
            }
        }
    }

    /// Removes all AX observers and clears storage.
    private func stopAllAXObservers() {
        for (_, entry) in axObservers {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), entry.source, .defaultMode)
        }
        axObservers.removeAll()
    }

    /// Attaches an AXObserver to the given app that fires on window-moved / resized / created / destroyed events.
    private func attachAXObserver(to app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, axObservers[pid] == nil else { return }
        // Skip our own process (handled via NSWindow notifications)
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        guard hasAccessibilityPermission else { return }

        var observer: AXObserver?
        // The C callback is a plain C function pointer — captures a raw unmanaged pointer to self.
        // We hop to the MainActor explicitly so WindowManager's actor isolation is respected.
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let err = AXObserverCreate(pid, { _, element, notification, refcon in
            guard let refcon = refcon else { return }
            let manager = Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue()
            let notificationName = notification as String
            let deminiaturised = notificationName == kAXWindowDeminiaturizedNotification
            let windowCreated = notificationName == kAXWindowCreatedNotification
            let windowDestroyed = notificationName == kAXUIElementDestroyedNotification
            let windowGeometryEvent = notificationName == kAXWindowMovedNotification
                || notificationName == kAXWindowResizedNotification
            let windowLifecycleEvent = windowCreated || windowDestroyed
            var processID: pid_t = 0
            let hasProcessID = windowLifecycleEvent && AXUIElementGetPid(element, &processID) == .success
            let cgWindowID = windowLifecycleEvent ? WindowManager.windowNumber(of: element) : nil
            var titleRef: CFTypeRef?
            if windowLifecycleEvent {
                _ = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
            }
            let title = titleRef as? String
            Task { @MainActor in
                if deminiaturised {
                    manager.restoreShownHeldApps(reason: "a window was un-minimised")
                } else {
                    if windowCreated {
                        manager.noteWindowCreated(processID: hasProcessID ? processID : nil,
                                                  cgWindowID: cgWindowID)
                    }
                    if windowDestroyed {
                        var roleRef: CFTypeRef?
                        let isNonWindowElement: Bool = {
                            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
                                  let role = roleRef as? String else { return false }
                            return role != kAXWindowRole
                        }()
                        if !isNonWindowElement {
                            // A destroyed AX element may no longer answer for its
                            // PID; its window ID/title can still identify the record.
                            manager.noteWindowDestroyed(processID: hasProcessID ? processID : nil,
                                                        cgWindowID: cgWindowID,
                                                        title: title)
                        }
                    }
                    manager.scheduleAXEventFlush(delay: 0,
                                                 urgent: windowLifecycleEvent,
                                                 geometryEvent: windowGeometryEvent)
                }
            }
        }, &observer)

        guard err == .success, let obs = observer else {
            log("AX observer: failed to create for pid \(pid) — err \(err.rawValue)", level: .verbose, type: .system)
            return
        }

        let axApp = WindowManager.createAXElement(for: pid)
        let notifications: [String] = [
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            // The one trigger that fires once a held window really is back.
            // Focus changes first: measured bringing TextEdit back from its
            // Dock icon, the app activated with the window still reading as
            // minimised, it read as shown 50 ms later, and this notification
            // arrived 438 ms after the activation. So the focus-change retry
            // looked, found nothing shown, and the window was never restored.
            kAXWindowDeminiaturizedNotification
        ]
        for n in notifications {
            // Errors here are expected for apps that don't expose AX windows — ignore them.
            AXObserverAddNotification(obs, axApp, n as CFString, selfPtr)
        }

        let src = AXObserverGetRunLoopSource(obs)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        axObservers[pid] = (observer: obs, source: src)
    }

    /// Removes and destroys the AX observer for a given PID.
    private func detachAXObserver(for pid: pid_t) {
        guard let entry = axObservers[pid] else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), entry.source, .defaultMode)
        axObservers.removeValue(forKey: pid)
    }

    /// Coalesces AX notification bursts and rate-limits expensive full window scans.
    /// A few apps emit these notifications while idle, so cancellation-based debouncing alone
    /// would repeatedly allocate tasks and keep the process awake.
    ///
    /// `urgent` is for a known lifecycle/desktop event. A move/resize event skips
    /// idle back-off only when the cheap WindowServer geometry signature confirms
    /// that a window actually changed; idle AX chatter stays throttled.
    func scheduleAXEventFlush(delay: UInt64 = 500_000_000,
                              urgent: Bool = false,
                              geometryEvent: Bool = false) { // 500 ms default
        guard isLiveLayoutServerReady || !initialWindowServerCaptureInFlight else { return }
        guard isLiveLayoutServerReady else {
            startInitialWindowServerCapture()
            return
        }
        let geometryChanged = geometryEvent && windowServerGeometryChangedSinceLastSample()
        let shouldFlushUrgently = urgent
        if (shouldFlushUrgently || geometryChanged) && isAXFlushScheduled {
            axEventDebounceTask?.cancel()
            isAXFlushScheduled = false
        }
        guard !isAXFlushScheduled else { return }
        isAXFlushScheduled = true

        // Keep live tracking responsive after a drag. Repeated idle notifications back off.
        // Geometry changes apply a 250ms trailing debounce so mid-drag frames are not sampled.
        let elapsed = lastAXCaptureDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let throttleDelay: UInt64 = {
            if shouldFlushUrgently { return 0 }
            if geometryChanged { return 250_000_000 }
            return UInt64(max(0, axIdleCaptureInterval - elapsed) * 1_000_000_000)
        }()
        let effectiveDelay = max(delay, throttleDelay)
        axEventDebounceTask = Task { [weak self] in
            if effectiveDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: effectiveDelay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self = self, self.isTracking else {
                self?.isAXFlushScheduled = false
                return
            }
            // Already on MainActor (inherited from the class isolation)
            self.isAXFlushScheduled = false
            self.lastAXCaptureDate = Date()
            self.flushPendingSaves()
        }
    }

    private func windowServerGeometryChangedSinceLastSample() -> Bool {
        let current = cgGeometrySignature()
        guard current.count == lastGeometrySignature.count else { return true }
        for (windowID, frame) in current {
            guard let previous = lastGeometrySignature[windowID], framesMatch(previous, frame) else {
                return true
            }
        }
        return false
    }

    private func startPolling() {

        trackingTask?.cancel()
        trackingTask = Task { [weak self] in
            // Initial capture is shared with event-driven mode and runs off the
            // main actor. Wait for it before beginning the compatibility poller.
            if let self = self, !self.isLiveLayoutServerReady {
                self.startInitialWindowServerCapture()
                while self.initialWindowServerCaptureInFlight && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }

            // Polling is a compatibility fallback. Start at five seconds for responsiveness,
            // then exponentially back off while the desktop is unchanged to avoid idle wakeups.
            var pollInterval: UInt64 = 5_000_000_000
            let maximumPollInterval: UInt64 = 60_000_000_000
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: pollInterval)
                } catch {
                    break
                }
                guard let self = self, isTracking else { continue }
                
                let fp = ScreenFingerprint.current()
                let currentRecords = self.captureAllWindows(for: fp, silent: true)
                
                var hasChanges = false
                if currentRecords.count != self.lastKnownWindows.count {
                    hasChanges = true
                } else {
                    for r in currentRecords {
                        if let last = self.lastKnownWindows[r.windowID] {
                            if abs(last.frame.origin.x - r.globalFrame.origin.x) > 2 ||
                               abs(last.frame.origin.y - r.globalFrame.origin.y) > 2 ||
                               abs(last.frame.width - r.globalFrame.width) > 2 ||
                               abs(last.frame.height - r.globalFrame.height) > 2 {
                                hasChanges = true
                                break
                            }
                        } else {
                            hasChanges = true
                            break
                        }
                    }
                }
                
                if hasChanges {
                    // Let the same settle gate, comparison and AutoSaveStore
                    // recording path handle changes in either tracking mode.
                    // Advancing `liveRecords` here would make that path see no
                    // difference and silently drop moved-layout captures.
                    self.flushPendingSaves()
                    pollInterval = 5_000_000_000
                } else {
                    pollInterval = min(pollInterval * 2, maximumPollInterval)
                }
            }
        }
    }

    private func handleExternalChanges(_: [WindowID: WindowRecord]) {
        // We now ignore the parameter and perform a full sync in flushPendingSaves
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            self?.flushPendingSaves()
        }
    }



    // MARK: - Persistence

    func persist() {
        guard !storeIsUnreadable else {
            log(
                "Refusing to save: \(saveURL.lastPathComponent) could not be read at launch, and saving now would overwrite it.",
                level: .necessary
            )
            return
        }
        do {
            let data = try JSONEncoder().encode(store)
            try data.write(to: saveURL, options: .atomic)
        } catch {
            log("Persist error: \(error)", level: .necessary)
        }
    }

    /// Keeps the first bad copy beside the original and refuses to save over
    /// it. A later launch must not replace that copy with a second, less
    /// interesting failure.
    private func markStoreUnreadable(_ reason: String) {
        storeIsUnreadable = true
        let backup = saveURL.appendingPathExtension("corrupt")
        if !FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.copyItem(at: saveURL, to: backup)
        }
        log(
            "\(saveURL.lastPathComponent) \(reason). A copy is at \(backup.lastPathComponent). Saving is disabled until this is resolved.",
            level: .necessary
        )
    }

    /// One key, named once. The migration is consumed from two places — a
    /// first run with no library, and a run that read one — and a literal
    /// repeated at both would eventually drift.
    private static let autoSaveOptInMarker = "autoSaveOptInMigrated"

    private func consumeAutoSaveOptInMigration() {
        UserDefaults.standard.set(true, forKey: Self.autoSaveOptInMarker)
    }

    private func load() {
        // Missing and unreadable are different things. The first is a first
        // run; the second is a library that is still on disk and still wanted.
        let data: Data
        do {
            data = try Data(contentsOf: saveURL)
        } catch CocoaError.fileReadNoSuchFile {
            // No library yet, so there is no legacy `autoSaveEnabled` to clear
            // and the decoder's own default applies. The migration must still
            // be marked consumed here, or the first launch skips it and the
            // SECOND one clears a choice the user made in between: they switch
            // the toggle on, it persists, and the next launch mistakes their
            // deliberate `true` for the legacy one and turns it back off.
            consumeAutoSaveOptInMigration()
            return
        } catch {
            // Deliberately NOT consumed. The library is still on disk and still
            // wanted; it has simply not been read. Marking the migration done
            // here would let a legacy `true` opt this user in the moment the
            // file becomes readable again.
            markStoreUnreadable("could not be read (\(error.localizedDescription))")
            return
        }

        var loaded: LayoutStore
        do {
            loaded = try JSONDecoder().decode(LayoutStore.self, from: data)
        } catch {
            markStoreUnreadable("could not be decoded (\(error.localizedDescription))")
            return
        }

        var migrated = false
        for (key, snap) in loaded.snapshots {
            if key == snap.screenKey {
                let newID = UUID().uuidString
                loaded.snapshots.removeValue(forKey: key)
                var updatedSnap = snap
                updatedSnap.id = UUID(uuidString: newID) ?? UUID()
                loaded.snapshots[newID] = updatedSnap
                if loaded.defaultSnapshotIDs[snap.screenKey] == nil {
                    loaded.defaultSnapshotIDs[snap.screenKey] = newID
                }
                migrated = true
            }
        }

        // Native full-screen windows are now supported again, so we no longer prune them here.

        // Purge old auto-save snapshots that were persisted by earlier app versions.
        // The live layout is now tracked via in-memory liveRecords and is never stored.
        var purged = false
        for (key, snap) in loaded.snapshots where snap.isAutoSave {
            loaded.snapshots.removeValue(forKey: key)
            if loaded.defaultSnapshotIDs[snap.screenKey] == key {
                loaded.defaultSnapshotIDs.removeValue(forKey: snap.screenKey)
            }
            purged = true
        }

        // One-time opt-out for stores written before the toggle meant anything.
        // Every one of them holds autoSaveEnabled == true purely because the
        // field round-tripped while nothing read it, and a present key beats
        // the decoder's default. Clearing it once keeps the feature genuinely
        // opt-in; after this the user's own choice is honoured normally.
        if !UserDefaults.standard.bool(forKey: Self.autoSaveOptInMarker) {
            if loaded.autoSaveEnabled {
                loaded.autoSaveEnabled = false
                log("Auto layout left off: the stored flag predates the setting and was never a choice",
                    level: .necessary, type: .autoSave)
            }
            consumeAutoSaveOptInMigration()
        }

        store = loaded
        pruneStore()
        if migrated || purged { persist() }
    }

    /// Removes 'ghost' records that no longer pass the filtering criteria (e.g. from accessory apps).
    private func pruneStore() {
        var changed = false
        for (snapKey, var snapshot) in store.snapshots {
            let originalCount = snapshot.records.count
            snapshot.records.removeAll { record in
                // Check if it's our own app
                if record.windowID.appBundleID == Bundle.main.bundleIdentifier ||
                   record.windowID.appName == ProcessInfo.processInfo.processName ||
                   record.windowID.appName == "RememberMyWindows" ||
                   record.windowID.appBundleID == "RememberMyWindows" {
                    return true
                }
                
                // Check if the app still exists and is 'regular'
                // We use the bundle ID if available, otherwise app name
                let appRef = record.windowID.appBundleID
                if let app = NSWorkspace.shared.runningApplications.first(where: { 
                    $0.bundleIdentifier == appRef || $0.localizedName == appRef 
                }) {
                    return app.activationPolicy != .regular && app.activationPolicy != .accessory
                }
                return false
            }
            if snapshot.records.count != originalCount {
                store.snapshots[snapKey] = snapshot
                changed = true
            }
        }
        if changed {
            persist()
            log("Pruned \(store.snapshots.values.reduce(0) { $0 + $1.records.count }) windows across all sessions", type: .system)
        }
    }

    // MARK: - Helpers

    private func defaultName(for fp: ScreenFingerprint) -> String {
        fp.readableName
    }

    func log(_ msg: String, level: LogLevel = .moderate, type: EventType = .system, details: [String]? = nil) {
        // Determine if we should record this log based on importance
        let currentLevelImportance: Int
        switch store.logLevel {
        case .necessary: currentLevelImportance = 0
        case .moderate:  currentLevelImportance = 1
        case .verbose:   currentLevelImportance = 2
        }

        let msgImportance: Int
        switch level {
        case .necessary: msgImportance = 0
        case .moderate:  msgImportance = 1
        case .verbose:   msgImportance = 2
        }

        // Dev debug logs bypass the user-facing importance threshold so the dev debug viewer always receives them.
        if type != .debug && msgImportance > currentLevelImportance {
            return
        }

        DebugLogSink.write(type: type.rawValue, msg: msg, details: details)
        let event = TrackingEvent(type: type, message: msg, details: details, date: Date())
        recentEvents.insert(event, at: 0)
        if recentEvents.count > 100 { recentEvents.removeLast() }
        print("[RememberMyWindows] [\(type.rawValue)] \(msg)")
        if let details = details {
            details.forEach { print("  - \($0)") }
        }
    }

    private func formatWindowDetail(record: WindowRecord) -> String {
        let app = record.windowID.appName ?? record.windowID.appBundleID
        let title = record.windowID.windowTitle
        let size = "\(record.globalFrame.width.clampedInt)×\(record.globalFrame.height.clampedInt)"
        let screen = record.screenName ?? "Unknown Screen"
        
        // If the window title is exactly the same as the app name, or contains it redundantly, simplify
        if title.isEmpty || title == app {
            return "\(app) [\(size)] on \(screen)"
        } else {
            return "\(app) '\(title)' [\(size)] on \(screen)"
        }
    }

    // MARK: - Location wait backstop

    /// Only ever armed from the two save park points, so a fired backstop always
    /// has a save to complete. `requestLocationPermission()` deliberately does
    /// not arm one: no save is waiting on it, and completing one there would
    /// write a layout the user never asked for.
    private func armLocationWaitBackstop(_ limit: TimeInterval, reason: String) {
        locationWaitTimer?.invalidate()
        locationWaitTimer = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.locationWaitDidTimeOut(after: limit, reason: reason) }
        }
    }

    private func cancelLocationWaitBackstop() {
        locationWaitTimer?.invalidate()
        locationWaitTimer = nil
    }

    private func locationWaitDidTimeOut(after limit: TimeInterval, reason: String) {
        locationWaitTimer = nil
        guard isWaitingForLocationPermission || isWaitingForLocationUpdate else { return }

        isWaitingForLocationPermission = false
        isWaitingForLocationUpdate = false
        locationWaitGaveUp = true

        log(
            "Gave up waiting for \(reason) after \(Int(limit))s. Saving without the location tag.",
            level: .necessary,
            type: .system
        )

        // The annotation is decorative. The layout is not.
        let name = pendingSaveName
        pendingSaveName = nil
        performSave(named: name)
    }

    // MARK: - CLLocationManagerDelegate
    
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            currentLocation = locations.last
            lastLocationTimestamp = Date()
            
            if isWaitingForLocationUpdate {
                isWaitingForLocationUpdate = false
                cancelLocationWaitBackstop()
                log("📍 Location received. Completing save...", level: .moderate, type: .system)
                performSave(named: pendingSaveName)
                pendingSaveName = nil
            }
        }
    }
    
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            log("Location error: \(error.localizedDescription)", type: .system)
            if isWaitingForLocationUpdate {
                isWaitingForLocationUpdate = false
                cancelLocationWaitBackstop()
                log("⚠️ Location update failed. Proceeding with save anyway.", type: .system)
                performSave(named: pendingSaveName)
                pendingSaveName = nil
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            let status = manager.authorizationStatus
            self.locationAuthorizationStatus = status
            
            // If authorized, start a single request to get the initial location
            if status != .notDetermined && status != .denied && status != .restricted {
                manager.requestLocation()
            }
            
            if isWaitingForLocationPermission && status != .notDetermined {
                isWaitingForLocationPermission = false
                cancelLocationWaitBackstop()
                let isAuthorized = status != .denied && status != .restricted
                log("Location permission updated (\(isAuthorized ? "authorized" : "denied")). Resuming save.", type: .system)
                performSave(named: pendingSaveName)
                pendingSaveName = nil
            }
        }
    }

    /// Helper to geocode and update a snapshot's location
    private func updateSnapshotLocation(key: String, location: CLLocation) {
        Task {
            let coder = CLGeocoder()
            if let placemarks = try? await coder.reverseGeocodeLocation(location),
               let first = placemarks.first {
                let addr = [first.name, first.locality, first.administrativeArea]
                    .compactMap { $0 }.joined(separator: ", ")
                await MainActor.run {
                    if self.store.snapshots[key] != nil {
                        self.store.snapshots[key]?.location = LocationInfo(
                            latitude: location.coordinate.latitude,
                            longitude: location.coordinate.longitude,
                            address: addr
                        )
                        self.persist()
                    }
                }
            }
        }
    }

    /// Sends the Command+Shift+R keystroke (Reader Mode / Media Video Pop-up) to the frontmost application.
    /// Can optionally check if there is an external monitor connected.
    func sendCommandToFrontmostApp(targetBundleID: String? = nil, snapshot: LayoutSnapshot? = nil, delayOverride: Double? = nil) {
        Task { @MainActor in
            await self.sendCommandToFrontmostAppAsync(targetBundleID: targetBundleID, snapshot: snapshot, delayOverride: delayOverride)
        }
    }

    func sendCommandToFrontmostAppAsync(targetBundleID: String? = nil, snapshot: LayoutSnapshot? = nil, delayOverride: Double? = nil) async {
        guard !isScreenLocked else {
            log("Command skipped: Screen is currently locked.", level: .verbose, type: .system)
            return
        }
        // Belt and braces at the sink. Callers already pass skipCommandSend for
        // every automatic path, but this types into somebody else's app, so the
        // rule is restated where the keystroke actually leaves: an auto layout
        // never sends one.
        guard snapshot?.isAutoSave != true && !self.store.autoSaveEnabled else {
            log("Command skipped: Saved Sessions mode is off (Auto Layout is active) or an auto layout has no chosen frontmost app.",
                level: .verbose, type: .system)
            return
        }
        guard AXIsProcessTrusted() else { return }
        
        let runningApps = NSWorkspace.shared.runningApplications
        var targetApp: NSRunningApplication?
        
        if let bundleID = targetBundleID {
            targetApp = runningApps.first(where: { $0.bundleIdentifier == bundleID || $0.localizedName == bundleID })
        }
        
        if targetApp == nil {
            targetApp = runningApps.first(where: { $0.isActive })
        }
        
        guard let app = targetApp else {
            log("Command skipped: No target application found to activate.", level: .verbose, type: .system)
            return
        }
        
        let appBundleID = app.bundleIdentifier ?? ""
        if let snap = snapshot, !snap.commandExcludedBundleIDs.contains(appBundleID) {
            log("Command skipped: App '\(app.localizedName ?? appBundleID)' is not enabled in the active layout.", level: .moderate, type: .system)
            return
        }
        
        // If external monitor restriction is active, verify that we have at least 2 screens connected
        if store.refreshFrontmostOnlyOnExternalDisplay {
            guard NSScreen.screens.count >= 2 else {
                log("Command skipped: Single monitor detected, but setting requires an external display.", level: .verbose, type: .system)
                return
            }
        }
        
        // Ensure the app is active and brought to frontmost status
        if !app.isActive {
            app.activate()
            if let url = app.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
            }
        }
        
        log("Sending Command+Shift+R (Reader/Video Mode) to app '\(app.localizedName ?? "")'", level: .moderate, type: .system)
        
        let delay = delayOverride ?? 0.3
        let shouldAnimate = store.showCommandOverlayAnimation
        
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        
        if shouldAnimate {
            CommandOverlayManager.shared.showOverlay(for: app)
        }
        
        let src = CGEventSource(stateID: .combinedSessionState)
        let rKeyDown = CGEvent(keyboardEventSource: src, virtualKey: 15, keyDown: true)
        rKeyDown?.flags = [.maskCommand, .maskShift]
        let rKeyUp = CGEvent(keyboardEventSource: src, virtualKey: 15, keyDown: false)
        rKeyUp?.flags = []
        
        rKeyDown?.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 50_000_000) // 50ms key down hold
        rKeyUp?.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 30_000_000) // 30ms settle
    }
}

// MARK: - Event model

enum EventType: String, Codable {
    case autoSave = "Auto-save"
    case manualSave = "Save"
    case restore = "Restore"
    case system = "System"
    /// Dev-only debug events. Filtered out of the normal Activity Log; only shown in the debug panel.
    case debug = "Debug"
}

struct TrackingEvent: Identifiable {
    let id = UUID()
    let type: EventType
    let message: String
    let details: [String]?
    let date: Date

    var timeString: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}


/// A file sink for the event log, off unless explicitly switched on.
///
/// `log(_:)` only prints, and a GUI app's stdout goes nowhere, so the verbose
/// stream that exists to explain a capture is unreadable exactly when it is
/// needed. This mirrors it to a file when the user asks for it:
///
///     defaults write com.netanel.remembermywindows debugLogToFile -bool YES
///
/// Off by default, so nothing is written to disk on an ordinary run.
enum DebugLogSink {
    private static var enabled: Bool {
        UserDefaults.standard.bool(forKey: "debugLogToFile")
    }
    private static let queue = DispatchQueue(label: "com.netanel.remembermywindows.debuglog")

    /// Roll the file over past this size, keeping one previous generation, so the
    /// log costs at most twice this on disk however long the app runs.
    ///
    /// Sized from what this log actually writes rather than picked round: an
    /// ordinary day is a few MB, so 8 MB holds several days of history while a
    /// runaway is capped instead of filling the disk. Without a bound this file
    /// only ever grows — it is append-only and nothing ever trims it.
    private static let rotateAtBytes: UInt64 = 8 * 1024 * 1024

    /// Measuring the file on every line would ask the filesystem thousands of
    /// times a minute for a number that moves slowly. Checking once every this
    /// many writes costs nothing and still catches growth long before it matters.
    private static let sizeCheckEveryWrites = 500

    private static let logURL: URL = FileManager.default
        .urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/RememberMyWindows", isDirectory: true)
        .appendingPathComponent("debug.log")

    private static let previousLogURL: URL =
        logURL.deletingLastPathComponent().appendingPathComponent("debug.log.1")

    /// Mutable, because rotation closes this handle and opens a new one. Every
    /// read and write of it happens on `queue`, which is what keeps it safe.
    private static var handle: FileHandle? = openHandle()
    private static var writesSinceSizeCheck = 0

    private static func openHandle() -> FileHandle? {
        guard enabled else { return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        let h = try? FileHandle(forWritingTo: logURL)
        _ = try? h?.seekToEnd()
        return h
    }

    /// Call on `queue` only.
    private static func rotateIfNeeded() {
        writesSinceSizeCheck += 1
        guard writesSinceSizeCheck >= sizeCheckEveryWrites else { return }
        writesSinceSizeCheck = 0

        // The handle is append-only, so its offset IS the file size. Cheaper
        // than asking the filesystem, and it cannot disagree with what we wrote.
        guard let h = handle, let size = try? h.offset(), size >= rotateAtBytes else { return }

        let fm = FileManager.default
        try? h.close()
        handle = nil
        try? fm.removeItem(at: previousLogURL)   // absent on the first rollover
        try? fm.moveItem(at: logURL, to: previousLogURL)
        handle = openHandle()

        // Say where the earlier lines went, so a reader who opens the new file
        // and finds it starting mid-story knows there is more next door.
        if let h = handle,
           let note = "\(stamp.string(from: Date())) [System] Log rolled over at \(size) bytes — earlier lines are in debug.log.1\n"
                .data(using: .utf8) {
            try? h.write(contentsOf: note)
        }
    }

    /// Carries the DATE, not just the time. Without it two lines an hour apart
    /// and two lines a week apart look identical, so the log cannot answer
    /// "did this start when I upgraded?" — which is most of what it is for.
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(type: String, msg: String, details: [String]?) {
        guard enabled else { return }
        // Stamped here rather than on the queue, so the line carries the time the
        // event happened rather than the time it reached the disk.
        var line = "\(stamp.string(from: Date())) [\(type)] \(msg)\n"
        for d in details ?? [] { line += "    - \(d)\n" }
        guard let data = line.data(using: .utf8) else { return }
        queue.async {
            if handle == nil {
                handle = openHandle()
            }
            rotateIfNeeded()
            guard let h = handle else { return }
            try? h.write(contentsOf: data)
        }
    }
}
