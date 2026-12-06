import Foundation

/// mur — `mur launch`: a program started through mur opens its window on
/// the workspace the user was on when they started it.
///
/// depot's browser launchers ask a running browser for a new window
/// (`open -n -b … --args --new-window`). The window belongs to the browser
/// already running, so nothing about it says it is new: it is titled
/// "New Tab - Brave" like the one the user closed on another workspace, and
/// `ClosedElsewhere` sent it there (recorded live, `mur.log`: "a window
/// like it ("New Tab - Brave") closed there while you were elsewhere"); the
/// browser's activation moved focus to the workspace of its last window
/// first, and the new one opened there. A window `mur launch` was told
/// about skips those guesses: its app is waited for (`PendingLaunches`),
/// and the next window of that app that will tile takes the launch's
/// workspace and is placed like any new window.
struct PendingLaunch: Equatable {
    let appId: String
    let workspace: String
    let deadline: Date
}

struct PendingLaunches {
    /// How long a launched app may take to open its window.
    static let span: TimeInterval = 30

    private(set) var launches: [PendingLaunch] = []

    mutating func expect(appId: String, workspace: String, now: Date) {
        launches.append(PendingLaunch(appId: appId, workspace: workspace, deadline: now.addingTimeInterval(Self.span)))
    }

    /// The oldest live launch of `appId`, taken: each launch places one window.
    mutating func take(appId: String, now: Date) -> PendingLaunch? {
        launches.removeAll { $0.deadline < now }
        guard let index = launches.firstIndex(where: { $0.appId == appId }) else { return nil }
        return launches.remove(at: index)
    }

    /// A launch of `appId` is still waiting for its window.
    func awaits(appId: String, now: Date) -> Bool {
        launches.contains { $0.appId == appId && $0.deadline >= now }
    }

    mutating func cancel(_ launch: PendingLaunch) {
        if let index = launches.lastIndex(of: launch) { launches.remove(at: index) }
    }
}

@MainActor var pendingLaunches = PendingLaunches()
/// Windows `mur launch` placed, until their registration is done: no ghost
/// cell, no restore by title.
@MainActor var launchedWindowIds: Set<WindowId> = []

/// The app a launch command opens a window of: `open -b <id>`, `open -a
/// <app>`, or a program inside an `.app` bundle. `bundleId` reads an app
/// bundle's identifier from its path or name.
func launchedAppId(_ command: [String], bundleId: (String) -> String?) -> String? {
    guard let program = command.first else { return nil }
    if (program as NSString).lastPathComponent == "open" {
        var i = 1
        while i < command.count, command[i] != "--args" {
            if command[i] == "-b", i + 1 < command.count { return command[i + 1] }
            if command[i] == "-a", i + 1 < command.count { return bundleId(command[i + 1]) }
            i += 1
        }
        return nil
    }
    if let range = program.range(of: ".app/Contents/MacOS/") {
        return bundleId(String(program[..<range.lowerBound]) + ".app")
    }
    return nil
}

/// The identifier of the app bundle at `pathOrName`: a path, or a name
/// looked up where apps are installed.
func appBundleId(_ pathOrName: String) -> String? {
    let expanded = (pathOrName as NSString).expandingTildeInPath
    let name = expanded.hasSuffix(".app") ? expanded : expanded + ".app"
    let installed = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", "~/Applications"]
        .map { (($0 as NSString).expandingTildeInPath as NSString).appendingPathComponent(name) }
    let candidates = expanded.contains("/") ? [expanded] : installed
    return candidates.lazy.compactMap { Bundle(path: $0)?.bundleIdentifier }.first
}
