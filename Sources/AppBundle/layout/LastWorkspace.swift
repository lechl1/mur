import AppKit
import Common
import Foundation

/// mur — AFTER A RESTART, THE WORKSPACE THE USER WAS ON IS IN FRONT AGAIN.
///
/// mur used to start on the first workspace whatever was on screen before it
/// quit (`just install` restarts it many times a day). It saves the focused
/// workspace and each monitor's visible one whenever they change
/// (`~/.config/mur/workspaces.json`), and `restoreLastWorkspaces` shows them
/// again at startup, BEFORE the first window scan: the startup batch then
/// registers into the right workspace and the restore moves the other
/// windows away from it, instead of the user's workspace being rebuilt
/// behind the first one.
struct LastWorkspaces: Codable, Equatable {
    var focused: String
    /// Visible workspace by monitor name.
    var byMonitor: [String: String]

    /// Which saved workspace to show on each current monitor (by index into
    /// `monitorNames`), the focused one last so it ends up focused. A monitor
    /// that is gone is skipped; the focused workspace is still shown, on
    /// whichever monitor `focusWorkspace` puts it.
    func plan(monitorNames: [String]) -> [(monitor: Int, workspace: String)] {
        monitorNames.enumerated().compactMap { i, name in
            byMonitor[name].flatMap { $0 == focused ? nil : (i, $0) }
        }
    }
}

final class LastWorkspaceStore {
    private let url: URL

    init(url: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/mur/workspaces.json")) {
        self.url = url
    }

    func load() -> LastWorkspaces? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LastWorkspaces.self, from: data)
    }

    func save(_ value: LastWorkspaces) {
        guard value != load() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

@MainActor private let lastWorkspaceStore = LastWorkspaceStore()

/// Save what's on screen now. Called on every workspace or monitor focus change.
@MainActor
func saveLastWorkspaces() {
    if isUnitTest { return } // tests must not overwrite the user's file
    var byMonitor: [String: String] = [:]
    for monitor in monitors { byMonitor[monitor.name] = monitor.activeWorkspace.name }
    lastWorkspaceStore.save(LastWorkspaces(focused: focus.workspace.name, byMonitor: byMonitor))
}

/// Show the saved workspaces again; false when nothing was saved.
@MainActor
func restoreLastWorkspaces() -> Bool {
    guard let saved = lastWorkspaceStore.load(), !saved.focused.isEmpty else { return false }
    let current = monitors
    for (i, name) in saved.plan(monitorNames: current.map(\.name)) {
        _ = current[i].setActiveWorkspace(Workspace.get(byName: name))
    }
    let restored = Workspace.get(byName: saved.focused).focusWorkspace()
    eprint("mur: \(Date.now.formatted(.iso8601)) startup: back on workspace \(saved.focused)\(restored ? "" : " (refused)")")
    return restored
}
