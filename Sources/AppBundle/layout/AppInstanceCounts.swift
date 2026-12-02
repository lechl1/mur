import AppKit
import Common

/// mur — A WINDOW THAT RAISES ITS APP'S COUNT IS NEW: IT STAYS WHERE IT OPENED.
///
/// mur steers a window that opens while it runs to another workspace in two
/// cases: restore mode (a terminal whose cwd or title matches a saved entry)
/// and a relaunched app (`workspaceOfRelaunchedApp`). Both exist for the
/// windows mur is WAITING for, the ones that were open before. A Ghostty
/// window the user opened with ⌘N in the same repo matched a saved terminal
/// just as well, and was moved off the workspace it opened on.
///
/// So mur counts each app's windows. It knows how many windows of an app it
/// is waiting for (`expectedWindowCount`): the app's open entries in the saved
/// arrangement during restore, the windows it had when it quit after a
/// relaunch. A window that brings the count ABOVE that is one more than ever
/// existed, so it is new and stays put. At or below it, it may be one coming
/// back and is steered as before. A close only lowers the count.
struct AppInstanceCounts {
    /// How far back from an app's termination its windows are counted. A
    /// quitting app closes its windows one by one before it terminates, so
    /// the count at termination is 0: what it had is the peak just before.
    static let quitSpan: TimeInterval = 10

    private var live: [String: Int] = [:]
    /// Each app's count after every change, newest last, pruned to what
    /// `noteTerminated` can still ask about.
    private var history: [String: [(at: Date, count: Int)]] = [:]
    private var atQuit: [String: Int] = [:]

    func count(_ appId: String) -> Int { live[appId] ?? 0 }

    mutating func opened(_ appId: String, at now: Date = .now) {
        record(appId, count(appId) + 1, at: now)
    }

    mutating func closed(_ appId: String, at now: Date = .now) {
        record(appId, max(0, count(appId) - 1), at: now)
    }

    /// Remember how many windows the app had just before it began quitting.
    mutating func noteTerminated(_ appId: String, at now: Date = .now) {
        let changes = history[appId] ?? []
        let since = now.addingTimeInterval(-Self.quitSpan)
        let before = changes.last(where: { $0.at < since })?.count ?? 0
        atQuit[appId] = changes.filter { $0.at >= since }.map(\.count).reduce(before, max)
    }

    func countAtQuit(_ appId: String) -> Int? { atQuit[appId] }

    /// Whether a window that brings its app to `count` windows is new.
    /// Unknown expectation (`nil`): nothing is waited for, so nothing says so.
    static func isNewInstance(count: Int, expected: Int?) -> Bool {
        guard let expected else { return false }
        return count > expected
    }

    private mutating func record(_ appId: String, _ count: Int, at now: Date) {
        live[appId] = count
        var changes = history[appId] ?? []
        changes.append((now, count))
        // Keep the last change older than the span: it's the count in effect then.
        let since = now.addingTimeInterval(-Self.quitSpan)
        if let lastOld = changes.lastIndex(where: { $0.at < since }) { changes.removeFirst(lastOld) }
        history[appId] = changes
    }
}

@MainActor var appInstanceCounts = AppInstanceCounts()

/// Windows that opened while mur runs and raised their app's count above
/// what mur waits for: the coordinated restore leaves them in their cell.
@MainActor var newInstanceWindowIds: Set<WindowId> = []

/// How many windows of `appId` mur is waiting for, or nil when it waits for
/// none (then no window is steered anyway).
@MainActor
func expectedWindowCount(appId: String, freshLaunch: Bool = false) -> Int? {
    if relaunchedApps.isRelaunch(appId), let n = appInstanceCounts.countAtQuit(appId) { return n }
    // A launch mur didn't see the quit of waits for the app's ghosts.
    if freshLaunch { return arrangementStore.ghostCount(appId: appId, isPlaced: isPlacedAnywhere) }
    if isRestoringWindowState, arrangementStore.entryCount > 0 { return arrangementStore.openEntryCount(appId: appId) }
    return nil
}

/// Whether a window of `appId` registering now, outside startup, is new.
@MainActor
func opensNewInstance(appId: String?, freshLaunch: Bool = false) -> Bool {
    guard !isStartup, let appId else { return false }
    return AppInstanceCounts.isNewInstance(
        count: appInstanceCounts.count(appId) + 1,
        expected: expectedWindowCount(appId: appId, freshLaunch: freshLaunch),
    )
}

/// Whether some workspace's grid holds `id`.
@MainActor
func isPlacedAnywhere(_ id: WindowId) -> Bool {
    Workspace.all.contains { $0.stackingLayout.placements[id] != nil }
}
