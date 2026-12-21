import SwiftUI
import AppKit

fileprivate struct AutoLayoutRecordMatches {
    let olderIndexByCurrentIndex: [Int: Int]
    let unmatchedCurrentIndices: [Int]
}

/// CG window numbers identify a live window, not a permanent identity. Window
/// Server can replace or recycle one while an app moves between Spaces, so a
/// match must also stay within the same app and fall back to stable window
/// details before a changed number is treated as a launch.
fileprivate enum AutoLayoutRecordMatcher {
    private struct CGWindowKey: Hashable {
        let bundleID: String
        let windowID: CGWindowID
    }

    static func match(current: [WindowRecord], older: [WindowRecord]) -> AutoLayoutRecordMatches {
        var unmatchedCurrent = Set(current.indices)
        var unmatchedOlder = Set(older.indices)
        var olderIndexByCurrentIndex: [Int: Int] = [:]

        func pair(_ currentIndex: Int, with olderIndex: Int) {
            olderIndexByCurrentIndex[currentIndex] = olderIndex
            unmatchedCurrent.remove(currentIndex)
            unmatchedOlder.remove(olderIndex)
        }

        func bestOlderIndex(for currentIndex: Int,
                            matching predicate: (WindowRecord, WindowRecord) -> Bool) -> Int? {
            let currentRecord = current[currentIndex]
            let candidates = unmatchedOlder
                .filter { predicate(currentRecord, older[$0]) }
                .sorted()
            return candidates.min { lhs, rhs in
                let lhsDistance = geometryDistance(currentRecord, older[lhs])
                let rhsDistance = geometryDistance(currentRecord, older[rhs])
                return lhsDistance == rhsDistance ? lhs < rhs : lhsDistance < rhsDistance
            }
        }

        // Exact IDs are the strongest match, but only inside the owning app:
        // WindowServer may recycle an ID after an app's window disappears.
        var olderByCGWindowID: [CGWindowKey: [Int]] = [:]
        for olderIndex in older.indices {
            guard let windowID = older[olderIndex].cgWindowID else { continue }
            let key = CGWindowKey(bundleID: older[olderIndex].windowID.appBundleID,
                                  windowID: windowID)
            olderByCGWindowID[key, default: []].append(olderIndex)
        }
        for currentIndex in current.indices {
            guard let windowID = current[currentIndex].cgWindowID else { continue }
            let key = CGWindowKey(bundleID: current[currentIndex].windowID.appBundleID,
                                  windowID: windowID)
            guard let olderIndex = olderByCGWindowID[key]?.first(where: { unmatchedOlder.contains($0) }) else {
                continue
            }
            pair(currentIndex, with: olderIndex)
        }

        // Titles survive most Space transitions and disambiguate multiple
        // windows belonging to one app. Empty titles are common without Screen
        // Recording permission, so they are handled by the index/geometry passes.
        for currentIndex in current.indices where unmatchedCurrent.contains(currentIndex) {
            let currentRecord = current[currentIndex]
            guard !currentRecord.windowID.windowTitle.isEmpty,
                  let olderIndex = bestOlderIndex(for: currentIndex, matching: { currentRecord, olderRecord in
                      currentRecord.windowID.appBundleID == olderRecord.windowID.appBundleID
                          && currentRecord.windowID.windowTitle == olderRecord.windowID.windowTitle
                  }) else { continue }
            pair(currentIndex, with: olderIndex)
        }

        // App-local indices are the next-best identity when a CG ID changes.
        for currentIndex in current.indices where unmatchedCurrent.contains(currentIndex) {
            let currentRecord = current[currentIndex]
            guard let olderIndex = bestOlderIndex(for: currentIndex, matching: { currentRecord, olderRecord in
                currentRecord.windowID.appBundleID == olderRecord.windowID.appBundleID
                    && currentRecord.windowID.appWindowIndex == olderRecord.windowID.appWindowIndex
            }) else { continue }
            pair(currentIndex, with: olderIndex)
        }

        // If IDs and ordering both changed during a Space transition, preserve
        // continuity by pairing remaining records from the same app by nearest
        // geometry. Pair only as many as existed before; any surplus current
        // records are genuine count increases and remain marked as additions.
        let bundleIDs = Set(unmatchedCurrent.map { current[$0].windowID.appBundleID }).sorted()
        for bundleID in bundleIDs {
            var currentIndices = unmatchedCurrent
                .filter { current[$0].windowID.appBundleID == bundleID }
                .sorted()
            var olderIndices = unmatchedOlder
                .filter { older[$0].windowID.appBundleID == bundleID }
                .sorted()

            while !currentIndices.isEmpty && !olderIndices.isEmpty {
                var bestPair: (currentIndex: Int, olderIndex: Int, distance: CGFloat)?
                for currentIndex in currentIndices {
                    for olderIndex in olderIndices {
                        let distance = geometryDistance(current[currentIndex], older[olderIndex])
                        if bestPair == nil || distance < bestPair!.distance {
                            bestPair = (currentIndex, olderIndex, distance)
                        }
                    }
                }
                guard let bestPair else { break }
                pair(bestPair.currentIndex, with: bestPair.olderIndex)
                currentIndices.removeAll { $0 == bestPair.currentIndex }
                olderIndices.removeAll { $0 == bestPair.olderIndex }
            }
        }

        return AutoLayoutRecordMatches(
            olderIndexByCurrentIndex: olderIndexByCurrentIndex,
            unmatchedCurrentIndices: current.indices.filter { unmatchedCurrent.contains($0) }
        )
    }

    /// Returns true if an unmatched window was already present at the exact same coordinates
    /// in recent history, indicating it returned from another Space rather than being newly launched.
    static func isReturningUnchangedWindow(
        _ record: WindowRecord,
        recentHistory: [[WindowRecord]],
        tolerance: CGFloat = 4
    ) -> Bool {
        for pastRecords in recentHistory {
            for past in pastRecords {
                guard past.windowID.appBundleID == record.windowID.appBundleID else { continue }
                let matchesID = (record.cgWindowID != nil && past.cgWindowID == record.cgWindowID)
                    || (!record.windowID.windowTitle.isEmpty && past.windowID.windowTitle == record.windowID.windowTitle)
                    || (past.windowID.appWindowIndex == record.windowID.appWindowIndex)
                guard matchesID else { continue }
                let sameFrame = abs(past.globalFrame.origin.x - record.globalFrame.origin.x) <= tolerance
                    && abs(past.globalFrame.origin.y - record.globalFrame.origin.y) <= tolerance
                    && abs(past.globalFrame.width - record.globalFrame.width) <= tolerance
                    && abs(past.globalFrame.height - record.globalFrame.height) <= tolerance
                let sameFS = past.isFullScreenMode == record.isFullScreenMode
                    && past.isNativeFullScreen == record.isNativeFullScreen
                if sameFrame && sameFS {
                    return true
                }
            }
        }
        return false
    }

    private static func geometryDistance(_ lhs: WindowRecord, _ rhs: WindowRecord) -> CGFloat {
        abs(lhs.globalFrame.origin.x - rhs.globalFrame.origin.x)
            + abs(lhs.globalFrame.origin.y - rhs.globalFrame.origin.y)
            + abs(lhs.globalFrame.width - rhs.globalFrame.width)
            + abs(lhs.globalFrame.height - rhs.globalFrame.height)
    }
}

enum AutoLayoutCaptureIndicator: Equatable {
    case sameWindowCount
    case addedWindows(Int)
    case history
    case unchanged
    case displayConnected
    case displayDisconnected

    var color: Color {
        Color(nsColor: nsColor)
    }

    var nsColor: NSColor {
        switch self {
        case .sameWindowCount:
            return .systemBlue
        case .addedWindows:
            return .systemGreen
        case .history:
            return .systemOrange
        case .unchanged:
            return .secondaryLabelColor
        case .displayConnected, .displayDisconnected:
            return .systemPurple
        }
    }

    static func classify(
        current: [WindowRecord],
        comparedTo older: [WindowRecord]?,
        previousCaptureBeforeOlder: [WindowRecord]? = nil,
        recentHistory: [[WindowRecord]] = [],
        startupBundleIDs: Set<String> = []
    ) -> (indicator: AutoLayoutCaptureIndicator, activityApps: [AutoLayoutCaptureAppIcon]) {
        guard let older else {
            // Strictly reserved for the baseline/oldest item at the last place of the list for aesthetic looks
            return (.history, [])
        }
        let matches = AutoLayoutRecordMatcher.match(current: current, older: older)
        let addedIndices = newlyAddedRecordIndices(
            current: current,
            older: older,
            matches: matches,
            recentHistory: recentHistory
        )

        if !addedIndices.isEmpty {
            let added = AutoLayoutCaptureAppIcon.apps(in: current, at: addedIndices)
            return (.addedWindows(addedIndices.count), added)
        }
        // Check if any window moved, resized, or changed full-screen state.
        let moved = AutoLayoutCaptureAppIcon.movedApps(current: current,
                                                     older: older,
                                                     matches: matches,
                                                     previousCaptureBeforeOlder: previousCaptureBeforeOlder)
        if !moved.isEmpty {
            return (.sameWindowCount, moved)
        }
        // This capture has an older comparison but no detected addition or movement.
        // Reserve orange history for the oldest row, which has no comparison at all.
        return (.unchanged, [])
    }

    /// Unmatched windows count as additions only when their app's window count rose
    /// and they are not unchanged windows returning from a recent capture.
    private static func newlyAddedRecordIndices(
        current: [WindowRecord],
        older: [WindowRecord],
        matches: AutoLayoutRecordMatches,
        recentHistory: [[WindowRecord]]
    ) -> [Int] {
        let olderCountByBundle = Dictionary(grouping: older, by: { $0.windowID.appBundleID })
            .mapValues(\.count)
        let currentCountByBundle = Dictionary(grouping: current, by: { $0.windowID.appBundleID })
            .mapValues(\.count)

        return matches.unmatchedCurrentIndices.filter { currentIndex in
            let bundleID = current[currentIndex].windowID.appBundleID
            let olderCount = olderCountByBundle[bundleID] ?? 0
            let currentCount = currentCountByBundle[bundleID] ?? 0
            guard olderCount == 0 || currentCount > olderCount else { return false }
            return !AutoLayoutRecordMatcher.isReturningUnchangedWindow(
                current[currentIndex],
                recentHistory: recentHistory
            )
        }
    }

    static func classify(windowCount: Int, comparedTo nextOlderWindowCount: Int?) -> Self {
        guard let nextOlderWindowCount else {
            return .history
        }
        if windowCount > nextOlderWindowCount {
            return .addedWindows(windowCount - nextOlderWindowCount)
        }
        return .sameWindowCount
    }

    /// Returns the exact UUIDs of windows that were added or whose frame/full-screen state changed.
    static func changedRecordIDs(
        current: [WindowRecord],
        comparedTo older: [WindowRecord]?,
        previousCaptureBeforeOlder: [WindowRecord]? = nil,
        recentHistory: [[WindowRecord]] = [],
        startupBundleIDs: Set<String> = []
    ) -> Set<UUID> {
        guard let older else { return [] }

        let matches = AutoLayoutRecordMatcher.match(current: current, older: older)
        var changedIDs = Set<UUID>()
        let addedIndices = newlyAddedRecordIndices(
            current: current,
            older: older,
            matches: matches,
            recentHistory: recentHistory
        )

        if !addedIndices.isEmpty {
            for currentIndex in addedIndices {
                changedIDs.insert(current[currentIndex].id)
            }
            return changedIDs
        }

        let moved = AutoLayoutCaptureAppIcon.movedApps(
            current: current,
            older: older,
            matches: matches,
            previousCaptureBeforeOlder: previousCaptureBeforeOlder
        )
        let allowedBundles = Set(moved.map(\.bundleID))

        for (currentIndex, olderIndex) in matches.olderIndexByCurrentIndex {
            let record = current[currentIndex]
            guard allowedBundles.contains(record.windowID.appBundleID) else { continue }
            guard hasGeometryOrFullScreenChange(record, comparedTo: older[olderIndex]) else { continue }
            // If full-screen changed, this is a genuine user action — never suppress.
            let fullScreenChanged = record.isFullScreenMode != older[olderIndex].isFullScreenMode
                || record.isNativeFullScreen != older[olderIndex].isNativeFullScreen
            if !fullScreenChanged, let oneStepPrevious = previousCaptureBeforeOlder {
                if AutoLayoutRecordMatcher.isReturningUnchangedWindow(record, recentHistory: [oneStepPrevious]) {
                    continue
                }
            }
            changedIDs.insert(record.id)
        }

        return changedIDs
    }

    fileprivate static func effectiveFrame(_ r: WindowRecord) -> CGRect {
        let screen = r.screenFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let clampedX = max(screen.minX, min(screen.maxX - min(r.globalFrame.width, screen.width), r.globalFrame.origin.x))
        let clampedY = max(screen.minY, min(screen.maxY - min(r.globalFrame.height, screen.height), r.globalFrame.origin.y))
        return CGRect(x: clampedX, y: clampedY, width: r.globalFrame.width, height: r.globalFrame.height)
    }

    fileprivate static func hasGeometryOrFullScreenChange(_ record: WindowRecord,
                                                           comparedTo olderRecord: WindowRecord,
                                                           tolerance: CGFloat = 4) -> Bool {
        let isFinderDesktop = record.windowID.appBundleID == "com.apple.finder" && record.windowID.windowTitle.isEmpty
        let fullScreenChanged = !isFinderDesktop && (
            record.isFullScreenMode != olderRecord.isFullScreenMode
            || record.isNativeFullScreen != olderRecord.isNativeFullScreen
        )
        if fullScreenChanged { return true }

        let curFrame = effectiveFrame(record)
        let oldFrame = effectiveFrame(olderRecord)

        return abs(curFrame.origin.x - oldFrame.origin.x) > tolerance
            || abs(curFrame.origin.y - oldFrame.origin.y) > tolerance
            || abs(curFrame.width - oldFrame.width) > tolerance
            || abs(curFrame.height - oldFrame.height) > tolerance
    }
}

/// The app icon and accessible app name associated with a capture change.
struct AutoLayoutCaptureAppIcon: Identifiable {
    let bundleID: String
    let appName: String?
    let image: NSImage

    var id: String { bundleID }

    var accessibilityName: String {
        guard let appName = appName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !appName.isEmpty else {
            return bundleID
        }
        return appName
    }

    /// Apps with matched windows whose geometry or full-screen state changed between captures.
    static func movedApps(
        older: [WindowRecord]?,
        current: [WindowRecord],
        tolerance: CGFloat = 4
    ) -> [AutoLayoutCaptureAppIcon] {
        guard let older else { return [] }
        let matches = AutoLayoutRecordMatcher.match(current: current, older: older)
        return movedApps(current: current, older: older, matches: matches, tolerance: tolerance)
    }

    private struct MovedAppDelta {
        let bundleID: String
        let appName: String?
        var maxDelta: CGFloat
        var sumDelta: CGFloat
        var hasFullScreenChange: Bool
    }

    fileprivate static func movedApps(current: [WindowRecord],
                                      older: [WindowRecord],
                                      matches: AutoLayoutRecordMatches,
                                      tolerance: CGFloat = 4,
                                      previousCaptureBeforeOlder: [WindowRecord]? = nil) -> [AutoLayoutCaptureAppIcon] {
        var appDeltas: [String: MovedAppDelta] = [:]
        var appOrder: [String] = []

        for (currentIndex, olderIndex) in matches.olderIndexByCurrentIndex.sorted(by: { $0.key < $1.key }) {
            let record = current[currentIndex]
            guard AutoLayoutCaptureIndicator.hasGeometryOrFullScreenChange(
                record,
                comparedTo: older[olderIndex],
                tolerance: tolerance
            ) else { continue }
            // If the full-screen state changed, this is an intentional user action — never suppress.
            // Untitled Finder desktop window full-screen flip is a macOS AX quirk and is not user full-screen action.
            let isFinderDesktop = record.windowID.appBundleID == "com.apple.finder" && record.windowID.windowTitle.isEmpty
            let fullScreenChanged = !isFinderDesktop && (
                record.isFullScreenMode != older[olderIndex].isFullScreenMode
                || record.isNativeFullScreen != older[olderIndex].isNativeFullScreen
            )
            if !fullScreenChanged, let oneStepPrevious = previousCaptureBeforeOlder {
                // Only suppress 1-step round-trip undo (e.g. temporary Space switch)
                if AutoLayoutRecordMatcher.isReturningUnchangedWindow(record, recentHistory: [oneStepPrevious], tolerance: tolerance) {
                    continue
                }
            }

            let curFrame = AutoLayoutCaptureIndicator.effectiveFrame(record)
            let oldFrame = AutoLayoutCaptureIndicator.effectiveFrame(older[olderIndex])
            let posDelta = abs(curFrame.origin.x - oldFrame.origin.x) + abs(curFrame.origin.y - oldFrame.origin.y)
            let dimDelta = abs(curFrame.width - oldFrame.width) + abs(curFrame.height - oldFrame.height)
            let totalDelta = posDelta + dimDelta

            let bundleID = record.windowID.appBundleID
            if var existing = appDeltas[bundleID] {
                existing.maxDelta = max(existing.maxDelta, totalDelta)
                existing.sumDelta += totalDelta
                if fullScreenChanged { existing.hasFullScreenChange = true }
                appDeltas[bundleID] = existing
            } else {
                appOrder.append(bundleID)
                appDeltas[bundleID] = MovedAppDelta(
                    bundleID: bundleID,
                    appName: record.windowID.appName,
                    maxDelta: totalDelta,
                    sumDelta: totalDelta,
                    hasFullScreenChange: fullScreenChanged
                )
            }
        }

        guard !appDeltas.isEmpty else { return [] }

        // If 3 or fewer apps changed, preserve standard capture order
        if appDeltas.count <= 3 {
            let changedApps = appOrder.compactMap { bundleID -> (bundleID: String, appName: String?)? in
                guard let delta = appDeltas[bundleID] else { return nil }
                return (delta.bundleID, delta.appName)
            }
            return resolve(changedApps)
        }

        // When more than 3 apps are detected, check real movement / dimension changes against cache.
        // The target is finding the real 1 app for the blue symbol row, but the absolute maximum is 3.
        let realMovementThreshold: CGFloat = 15.0
        let frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        let candidates = Array(appDeltas.values)
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.hasFullScreenChange != rhs.hasFullScreenChange {
                return lhs.hasFullScreenChange
            }
            let lhsIsFront = (lhs.bundleID == frontmostID && lhs.maxDelta >= realMovementThreshold)
            let rhsIsFront = (rhs.bundleID == frontmostID && rhs.maxDelta >= realMovementThreshold)
            if lhsIsFront != rhsIsFront {
                return lhsIsFront
            }
            return lhs.maxDelta > rhs.maxDelta
        }

        let realMoved = sorted.filter { $0.hasFullScreenChange || $0.maxDelta >= realMovementThreshold }
        let selected: [MovedAppDelta]
        if realMoved.count == 1 {
            selected = [realMoved[0]]
        } else if realMoved.count >= 2 {
            // If top app dominates (e.g. >= 40pt and >= 2.5x the second app), isolate to the real 1 app
            if let first = realMoved.first,
               first.maxDelta >= 40,
               first.maxDelta >= realMoved[1].maxDelta * 2.5,
               first.bundleID == frontmostID || !realMoved[1].hasFullScreenChange {
                selected = [first]
            } else {
                selected = Array(realMoved.prefix(3))
            }
        } else {
            // If none reached 15pt, pick the single app with highest delta as the real 1 app
            selected = [sorted[0]]
        }

        return resolve(selected.map { ($0.bundleID, $0.appName) })
    }

    fileprivate static func apps(in records: [WindowRecord], at indices: [Int]) -> [AutoLayoutCaptureAppIcon] {
        var changedApps: [(bundleID: String, appName: String?)] = []
        for index in indices {
            let record = records[index]
            let bundleID = record.windowID.appBundleID
            if !changedApps.contains(where: { $0.bundleID == bundleID }) {
                changedApps.append((bundleID, record.windowID.appName))
            }
        }
        return resolve(changedApps)
    }

    private static func resolve(_ apps: [(bundleID: String, appName: String?)]) -> [AutoLayoutCaptureAppIcon] {
        apps.map { app in
            AutoLayoutCaptureAppIcon(
                bundleID: app.bundleID,
                appName: app.appName,
                image: AppIconColorCache.appIcon(for: app.bundleID, appName: app.appName)
                    ?? NSWorkspace.shared.icon(for: .application)
            )
        }
    }
}

/// Shared data and formatting for one capture row in the menu bar and main window.
struct AutoLayoutCapturePresentation: Identifiable {
    let entry: AutoSaveEntry
    let isLatest: Bool
    let matchesCurrentScreens: Bool
    let changeIndicator: AutoLayoutCaptureIndicator
    let activityApps: [AutoLayoutCaptureAppIcon]
    let triggeringRecordIDs: Set<UUID>

    var id: UUID { entry.id }

    /// Projects one display's newest-first entries into the rows both capture lists render.
    @MainActor
    static func make(
        from entries: [AutoSaveEntry],
        displayScreenKey: String,
        currentScreenKey: String,
        latestEntryID: UUID? = nil
    ) -> [AutoLayoutCapturePresentation] {
        let displayEntries = entries.filter { $0.screenKey == displayScreenKey }
        // Capture the startup baseline once on the main thread and thread it
        // through the classifier so the static functions stay nonisolated.
        let startupIDs = WindowManager.shared.startupBundleIDs

        return displayEntries.enumerated().map { index, entry in
            let remainingEntries = displayEntries.dropFirst(index + 1)
            let nextOlder = remainingEntries.first
            let oneStepPrevious = remainingEntries.dropFirst().first?.records
            let recentHistory = remainingEntries.prefix(5).map(\.records)

            let indicator: AutoLayoutCaptureIndicator
            let activityApps: [AutoLayoutCaptureAppIcon]
            let triggeringRecordIDs: Set<UUID>

            if entry.isDisplayConnection {
                indicator = .displayConnected
                activityApps = []
                triggeringRecordIDs = []
            } else if entry.isDisplayDisconnection {
                indicator = .displayDisconnected
                activityApps = []
                triggeringRecordIDs = []
            } else {
                let classification = AutoLayoutCaptureIndicator.classify(
                    current: entry.records,
                    comparedTo: nextOlder?.records,
                    previousCaptureBeforeOlder: oneStepPrevious,
                    recentHistory: Array(recentHistory),
                    startupBundleIDs: startupIDs
                )
                indicator = classification.indicator
                activityApps = classification.activityApps
                triggeringRecordIDs = AutoLayoutCaptureIndicator.changedRecordIDs(
                    current: entry.records,
                    comparedTo: nextOlder?.records,
                    previousCaptureBeforeOlder: oneStepPrevious,
                    recentHistory: Array(recentHistory),
                    startupBundleIDs: startupIDs
                )
            }

            return AutoLayoutCapturePresentation(
                entry: entry,
                isLatest: latestEntryID.map { entry.id == $0 } ?? (index == 0),
                matchesCurrentScreens: entry.screenKey == currentScreenKey,
                changeIndicator: indicator,
                activityApps: activityApps,
                triggeringRecordIDs: triggeringRecordIDs
            )
        }
    }

    /// The shared, localized row label used by both interfaces.
    func title(at now: Date, language: AppLanguage) -> String {
        let age = ageLabel(at: now, language: language)
        let count = entry.windowCount

        if changeIndicator == .displayConnected {
            let format = count == 1 ? "Display Connected (%@) · 1 window" : "Display Connected (%@) · %d windows"
            return count == 1
                ? String(format: format.localized(language), age)
                : String(format: format.localized(language), age, count)
        }

        if changeIndicator == .displayDisconnected {
            let format = count == 1 ? "Unplugged (%@) · 1 window" : "Unplugged (%@) · %d windows"
            return count == 1
                ? String(format: format.localized(language), age)
                : String(format: format.localized(language), age, count)
        }

        if isLatest {
            let format = count == 1 ? "Latest (%@) · 1 window" : "Latest (%@) · %d windows"
            return count == 1
                ? String(format: format.localized(language), age)
                : String(format: format.localized(language), age, count)
        }

        let format = count == 1 ? "%@ · 1 window" : "%@ · %d windows"
        return count == 1
            ? String(format: format.localized(language), age)
            : String(format: format.localized(language), age, count)
    }

    /// The first text segment in the main-window timeline row.
    func ageTitle(at now: Date, language: AppLanguage) -> String {
        let age = ageLabel(at: now, language: language)
        if changeIndicator == .displayConnected {
            return String(format: "Display Connected (%@)".localized(language), age)
        }
        if changeIndicator == .displayDisconnected {
            return String(format: "Unplugged (%@)".localized(language), age)
        }
        guard isLatest else { return age }
        return String(format: "Latest (%@)".localized(language), age)
    }

    /// The trailing count label in the main-window timeline row.
    func windowCountTitle(language: AppLanguage) -> String {
        entry.windowCount == 1
            ? "1 window".localized(language)
            : "\(entry.windowCount) \("windows".localized(language))"
    }

    private func ageLabel(at now: Date, language: AppLanguage) -> String {
        let seconds = now.timeIntervalSince(entry.capturedAt)
        let formatter = DateComponentsFormatter()
        var calendar = Calendar.current
        calendar.locale = language.locale
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = seconds < 3600
            ? [.minute]
            : (seconds <= AutoLayoutHeroCard.dayDisplayThreshold ? [.hour] : [.day])

        if seconds < 60 {
            if isLatest {
                return "just now".localized(language)
            }
            let oneMinute = formatter.string(from: 60) ?? "1 minute"
            return String(format: "%@ ago".localized(language), oneMinute)
        }

        let spelled = formatter.string(from: seconds) ?? ""
        guard !spelled.isEmpty else {
            let fallbackMinute = formatter.string(from: 60) ?? "1 minute"
            return isLatest
                ? "just now".localized(language)
                : String(format: "%@ ago".localized(language), fallbackMinute)
        }
        return String(format: "%@ ago".localized(language), spelled)
    }
}

/// The Auto layout's place in the sidebar.
///
/// A one-button restore of an arrangement nobody saved by hand has to show
/// what it is about to do, or there is no reason to trust it. So the card
/// leads with three facts: when the capture was taken, how many windows it
/// holds, and which display setup it came from.
///
/// Takes plain values rather than reaching into `WindowManager`, so it can be
/// rendered on its own and looked at.
struct AutoLayoutHeroCard: View {

    let capturedAt: Date?
    /// The main-window timeline age can trail the selected capture without
    /// delaying selection feedback or the preview. Other presentations use
    /// `capturedAt` directly.
    var timelineCapturedAt: Date? = nil
    let windowCount: Int
    let screenName: String?
    let matchesCurrentScreens: Bool
    let tint: Color
    let language: AppLanguage
    let onRestore: () -> Void
    /// The full display-scoped ring, newest first. The newest entry is also shown above.
    var captures: [AutoLayoutCapturePresentation] = []
    var onRestoreCapture: (UUID) -> Void = { _ in }
    var selectedCaptureID: UUID? = nil
    var isViewingNonLiveLayout: Bool = false
    var onSelectCapture: ((UUID) -> Void)? = nil
    var isExpanded: Binding<Bool>? = nil
    @State private var internalExpanded: Bool = true
    @State private var isHeaderHovered: Bool = false
    /// Briefly true after a new capture arrives (not while a non-live layout is selected).
    @State private var justUpdated: Bool = false
    @State private var updateFlashTask: Task<Void, Never>? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.liquidGlassEnabled) private var liquidGlassEnabled

    private var expandedBinding: Binding<Bool> {
        isExpanded ?? $internalExpanded
    }

    /// How old a capture may be before the card stops looking confident.
    /// Restoring a days-old layout is worse than not restoring, so past this
    /// the card mutes rather than raising a warning nobody asked for.
    static let staleAfter: TimeInterval = 60 * 60 * 12

    /// Keep hour precision until a capture is more than two days old. A
    /// "1 day ago" label is too vague for the first 48 hours of the timeline.
    static let dayDisplayThreshold: TimeInterval = 48 * 60 * 60

    /// Injectable so the stale and fresh states can both be rendered.
    var now: Date = Date()

    private var age: TimeInterval? { capturedAt.map { now.timeIntervalSince($0) } }
    private var isStale: Bool { (age ?? .infinity) > Self.staleAfter }
    private var hasCapture: Bool { capturedAt != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 10)

            if let capturedAt {
                Text(relativeAge)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(isStale ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .accessibilityLabel(Text(String(format: "Captured %@".localized(language),
                                                    relativeAge)))
                    .padding(.bottom, 10)

                HStack(spacing: 6) {
                    Image(systemName: "macwindow")
                        .mainWindowSymbolAnimation(.wiggleByLayer)
                    Text(windowCount == 1 ? "1 window".localized(language) : "\(windowCount) \("windows".localized(language))")
                    if let screenName {
                        Text("·").foregroundStyle(.tertiary)
                        Text(screenName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .mainWindowSymbolHoverRegion()

                // A stale card mutes its heading and its age, so the button
                // must come down with them. Leaving the loudest element at full
                // strength undoes the point of muting the rest.
                restoreButton
                    .padding(.top, 10)

                // Only the display mismatch gets a line, because that is a
                // fact the card cannot show any other way. Age is carried by
                // the muting alone: a stale card is meant to look stale, not to
                // argue with the user about it.
                if !matchesCurrentScreens {
                    footnote("Captured on a different display setup.", systemImage: "display.trianglebadge.exclamationmark")
                        .padding(.top, 8)
                }

                if !captures.isEmpty {
                    recentCaptures
                        .padding(.top, 10)
                }
            } else {
                // No capture recorded yet — show a disabled placeholder button
                // so the layout stays consistent, then explain why.
                noCaptureButton
                    .padding(.top, 4)
                footnote("Nothing captured yet. Move a window and it will appear here.", systemImage: "macwindow.badge.plus")
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: capturedAt) { _, newDate in
            // Only flash when the user is looking at the live/latest state,
            // not while they are browsing a non-live layout.
            guard newDate != nil, !shouldShowRestoreAction else { return }
            updateFlashTask?.cancel()
            withAnimation(.easeInOut(duration: 0.25)) { justUpdated = true }
            updateFlashTask = Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.4)) { justUpdated = false }
            }
        }
    }

    /// A restore action appears whenever the focused layout is not the live one.
    private var shouldShowRestoreAction: Bool {
        guard let selectedCaptureID else { return false }
        return isViewingNonLiveLayout || selectedCaptureID != captures.first(where: \.isLatest)?.id
    }

    @ViewBuilder
    private var restoreButton: some View {
        // Label varies by state:
        //   • No capture at all        → disabled, "No Capture Yet"
        //   • Live layout, no history focus → passive, "Layout Saved" (clock)
        //   • Any non-live layout focused  → "Restore" (back-arrow), disabled when displays differ
        //
        // The card heading (AUTO LAYOUT TIMELINE) already distinguishes this
        // button from the toolbar's Restore. Accessibility labels spell it out
        // explicitly so VoiceOver users hear the difference.
        if #available(macOS 26.0, *), liquidGlassEnabled {
            restoreButtonContent
                .glassEffect(
                    .regular.tint(tint.opacity(isStale ? 0.26 : 0.42)).interactive(),
                    in: .rect(cornerRadius: 18)
                )
                .overlay {
                    LiquidGlassSpecularRim(
                        cornerRadius: 18,
                        isSelected: !isStale,
                        isNested: true,
                        tint: tint
                    )
                }
        } else {
            restoreButtonContent
                .background(
                    .ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(tint.opacity(isStale ? 0.24 : 0.35), lineWidth: 1)
                }
        }
    }

    /// The inner content of the restore button, split by interaction mode.
    ///
    /// - **Non-live selection**: a real button labeled "Restore", disabled when
    ///   the selected capture belongs to another display setup.
    /// - **Live selection**: a non-interactive label that flashes
    ///   "Layout updated ✓" for 2.5 s after every new capture, then rests as
    ///   "Layout Saved". Nothing happens on tap — the layout is already current.
    @ViewBuilder
    private var restoreButtonContent: some View {
        if shouldShowRestoreAction {
            // Restore the selected capture when its display setup is applicable.
            Button(action: onRestore) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.uturn.backward")
                        .mainWindowSymbolAnimation(.flip, capturesClicks: false)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(tint)
                    Text("Restore".localized(language))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .mainWindowSymbolHoverRegion()
            .disabled(!matchesCurrentScreens)
            .opacity(matchesCurrentScreens ? 1 : 0.42)
            .accessibilityLabel(Text("Restore the selected earlier capture".localized(language)))
        } else {
            // Passive: non-interactive status label. Flashes "Layout updated ✓"
            // briefly after a new capture, then returns to "Layout Saved".
            let icon  = justUpdated ? "checkmark.circle.fill" : "clock"
            let label = justUpdated
                ? "Layout updated".localized(language)
                : "Layout Saved".localized(language)
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .mainWindowSymbolAnimation(justUpdated ? .breathePlain : .wiggleByLayer,
                                              capturesClicks: false)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(justUpdated ? Color.green : tint)
                Text(label)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .opacity(matchesCurrentScreens ? 1 : 0.42)
            .accessibilityLabel(Text(label))
            .accessibilityAddTraits(.isStaticText)
        }
    }

    /// Disabled placeholder shown when no capture exists yet.
    private var noCaptureButton: some View {
        let content = HStack(spacing: 7) {
            Image(systemName: "clock.badge.questionmark")
                .mainWindowSymbolAnimation(.breathePlain, capturesClicks: false)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("No Capture Yet".localized(language))
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)

        return Group {
            if #available(macOS 26.0, *), liquidGlassEnabled {
                content
                    .glassEffect(
                        .regular.tint(Color.secondary.opacity(0.12)).interactive(),
                        in: .rect(cornerRadius: 18)
                    )
                    .overlay {
                        LiquidGlassSpecularRim(
                            cornerRadius: 18,
                            isNested: true
                        )
                    }
            } else {
                content
                    .background(
                        .ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.20), lineWidth: 1)
                    }
            }
        }
        .opacity(0.55)
        .accessibilityLabel(Text("No capture recorded yet".localized(language)))
        .accessibilityAddTraits(.isButton)
        .accessibilityRemoveTraits(.isSelected)
    }

    /// The same newest-first capture ring shown in the menu-bar list.
    private var recentCaptures: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                    expandedBinding.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text("Recent Auto Captures".localized(language))
                        .font(.system(size: 12, weight: .semibold))

                    captureCountBadge

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expandedBinding.wrappedValue ? 90 : 0))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHeaderHovered = hovering
            }
            .liquidGlass(
                cornerRadius: expandedBinding.wrappedValue ? 10 : 12,
                tint: tint,
                isHovered: isHeaderHovered
            )

            if expandedBinding.wrappedValue {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(captures) { capture in
                        CaptureRow(
                            capture: capture,
                            isSelected: selectedCaptureID == capture.id,
                            isViewingNonLiveLayout: isViewingNonLiveLayout,
                            title: capture.title(at: now, language: language),
                            now: now,
                            tint: tint,
                            language: language,
                            action: {
                                if let onSelect = onSelectCapture {
                                    onSelect(capture.id)
                                } else {
                                    onRestoreCapture(capture.id)
                                }
                            }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .liquidGlass(cornerRadius: 14, style: .nestedCard)
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: expandedBinding.wrappedValue)
    }

    @ViewBuilder
    private var captureCountBadge: some View {
        let label = Text("\(captures.count)")
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)

        if #available(macOS 26.0, *), liquidGlassEnabled {
            label.glassEffect(.regular, in: Capsule())
        } else {
            label.background(
                Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                in: Capsule()
            )
        }
    }

    /// A row that displays or restores one auto capture.
    private struct CaptureRow: View {
        let capture: AutoLayoutCapturePresentation
        var isSelected: Bool = false
        var isViewingNonLiveLayout: Bool = false
        let title: String
        let now: Date
        let tint: Color
        let language: AppLanguage
        let action: () -> Void

        @State private var isHovering = false

        private var isApplicable: Bool { capture.matchesCurrentScreens }
        private var isDimmed: Bool { !isSelected && (isViewingNonLiveLayout || !isApplicable) }

        private var rowAccessibilityLabel: String {
            guard !capture.activityApps.isEmpty else { return title }
            let appNames = capture.activityApps.map(\.accessibilityName).joined(separator: ", ")
            let changedApps = String(format: "Apps changed: %@".localized(language), appNames)
            return "\(title). \(changedApps)"
        }

        var body: some View {
            Button(action: action) {
                HStack(spacing: 7) {
                    captureIndicator

                    Text(capture.ageTitle(at: now, language: language))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(isDimmed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .layoutPriority(0)

                    Spacer(minLength: 8)

                    if !capture.activityApps.isEmpty {
                        appIcons
                    }

                    Text(capture.windowCountTitle(language: language))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .liquidGlass(
                    cornerRadius: 8,
                    isSelected: isSelected,
                    tint: tint,
                    isHovered: isHovering && isApplicable
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isApplicable)
            .opacity(isDimmed ? 0.48 : 1)
            .mainWindowSymbolHoverRegion()
            .onHover { isHovering = $0 }
            .accessibilityElement(children: .ignore)
            .help(isApplicable
                  ? Text("Select and view this capture".localized(language))
                  : Text("Captured on a different display setup.".localized(language)))
            .accessibilityLabel(Text(rowAccessibilityLabel))
            .accessibilityValue(Text(isSelected ? "Selected".localized(language) : ""))
        }

        private var appIcons: some View {
            HStack(spacing: 4) {
                ForEach(Array(capture.activityApps.prefix(4))) { appIcon in
                    Image(nsImage: appIcon.image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 16, height: 16)
                        .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                }

                if capture.activityApps.count > 4 {
                    Text("+\(capture.activityApps.count - 4)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize()
            .accessibilityHidden(true)
        }

        @ViewBuilder
        private var captureIndicator: some View {
            if !isApplicable {
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .mainWindowSymbolAnimation(.wiggleByLayer, capturesClicks: false)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 20)
            } else {
                switch capture.changeIndicator {
                case .sameWindowCount:
                    Image(systemName: "rectangle.and.arrow.up.right.and.arrow.down.left")
                        .mainWindowSymbolAnimation(.wiggleByLayer, capturesClicks: false)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(capture.changeIndicator.color)
                        .frame(width: 20)
                case .addedWindows(let count):
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text("\(count)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                        Text("+")
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .baselineOffset(2)
                    }
                    .foregroundStyle(capture.changeIndicator.color)
                    .frame(minWidth: 20)
                case .history, .unchanged:
                    Image(systemName: "clock.arrow.circlepath")
                        .mainWindowSymbolAnimation(.wiggleByLayer, capturesClicks: false)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(capture.changeIndicator.color)
                        .frame(width: 20)
                case .displayConnected:
                    Image(systemName: "display.2")
                        .mainWindowSymbolAnimation(.wiggleByLayer, capturesClicks: false)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(capture.changeIndicator.color)
                        .frame(width: 20)
                case .displayDisconnected:
                    Image(systemName: "laptopcomputer")
                        .mainWindowSymbolAnimation(.wiggleByLayer, capturesClicks: false)
                        .symbolRenderingMode(.monochrome)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .mainWindowSymbolAnimation(.wiggleByLayer)
                .font(.system(size: 14, weight: .semibold))
            Text("AUTO LAYOUT TIMELINE".localized(language))
                .font(.system(size: 13, weight: .bold))
            Spacer()
            if hasCapture && !matchesCurrentScreens {
                Label {
                    Text("OTHER DISPLAYS".localized(language))
                } icon: {
                    Image(systemName: "display.trianglebadge.exclamationmark")
                        .mainWindowSymbolAnimation(.breathe)
                }
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(!hasCapture || isStale ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint))
        .mainWindowSymbolHoverRegion()
    }

    private func footnote(_ text: String, systemImage: String) -> some View {
        Label {
            Text(text.localized(language))
        } icon: {
            Image(systemName: systemImage)
                .mainWindowSymbolAnimation(.breathePlain)
        }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .mainWindowSymbolHoverRegion()
    }

    /// Spelled out rather than using `Text(_:style:.relative)`, which cannot be
    /// given a reference date and so cannot be rendered for a chosen age.
    private var relativeAge: String {
        guard let date = timelineCapturedAt ?? capturedAt else { return "" }
        return age(of: date)
    }

    private func age(of date: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        let f = DateComponentsFormatter()
        var calendar = Calendar.current
        calendar.locale = language.locale
        f.calendar = calendar
        f.unitsStyle = .full
        f.maximumUnitCount = 1
        f.allowedUnits = seconds < 3600
            ? [.minute]
            : (seconds <= Self.dayDisplayThreshold ? [.hour] : [.day])
        let spelled = f.string(from: max(seconds, 60)) ?? ""
        // The formatter localises the quantity; the suffix has to be localised
        // too, or a Hebrew system reads "5 דקות ago" in the largest text on the
        // card. A format string rather than concatenation, because the suffix
        // does not follow the quantity in every language.
        guard !spelled.isEmpty else { return "just now".localized(language) }
        return String(format: "%@ ago".localized(language), spelled)
    }
}
