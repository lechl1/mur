import AppKit
import Common

/// mur — A RELAUNCHED APP'S WINDOWS GO BACK TO THEIR WORKSPACES.
///
/// `depot sync` / `depot install` quits an app it replaces and opens it
/// again (`open <bundle>`). The new process's parent is launchd, so
/// `workspaceOfParentProcess` has nothing to say and every window landed
/// on the focused workspace. mur remembers when each app quit; a window
/// that app opens within `relaunchWindow` goes to the workspace its ghost
/// is on in the saved arrangement (`ArrangementStore.ghostWorkspace`): the
/// ghost with its title, else the app's ghosts if they're all on one
/// workspace. A window opened any other time still joins the workspace the
/// user is on: steering a window the user just opened made it vanish.
///
/// A FRESHLY LAUNCHED app counts too, however long ago it quit, whoever
/// quit it, and whether mur saw it go (`isFreshLaunch`): its windows within
/// `freshLaunchSpan` of its process starting go back to its ghosts'
/// workspace. Only the 10 minutes after a quit counted, so an app reopened
/// later (creeper, 14 minutes after a quit on workspace 6) piled up on the
/// focused workspace. Windows past the app's ghosts stay where they open
/// (`expectedWindowCount`).
@MainActor
struct RelaunchedApps {
    /// Long enough for a quit, a `brew reinstall` (download included) and a
    /// reopen.
    static let relaunchWindow: TimeInterval = 600

    private var terminatedAt: [String: Date] = [:]

    mutating func noteTerminated(_ appId: String, at now: Date = .now) {
        terminatedAt[appId] = now
    }

    func isRelaunch(_ appId: String, at now: Date = .now, away: AwayTime = awayTime) -> Bool {
        guard let t = terminatedAt[appId] else { return false }
        return away.presentTime(from: t, to: now) <= Self.relaunchWindow
    }

    /// How long after its process starts an app's windows are the ones it
    /// opens on launch (reopening its last windows, a slow Electron app
    /// mapping its first) rather than windows the user asks it for.
    static let freshLaunchSpan: TimeInterval = 60

    /// Whether an app launched at `launch` is starting up at `now`, time
    /// away not counted (`AwayTime`). Pure, so it can be tested.
    static func isFreshLaunch(_ launch: Date?, at now: Date = .now, away: AwayTime = AwayTime()) -> Bool {
        guard let launch else { return false }
        return launch <= now && away.presentTime(from: launch, to: now) <= freshLaunchSpan
    }
}

/// Whether `macApp`'s process started a moment ago, while mur runs.
@MainActor
func isFreshLaunch(_ macApp: MacApp) -> Bool {
    !isStartup && RelaunchedApps.isFreshLaunch(macApp.runningApp.launchDate, away: awayTime)
}

@MainActor var relaunchedApps = RelaunchedApps()

/// The workspace a window of a just-relaunched app goes back to; nil when
/// the app didn't just quit or nothing names a workspace for this window.
@MainActor
func workspaceOfRelaunchedApp(_ macApp: MacApp, windowId: UInt32) async -> Workspace? {
    guard let appId = macApp.rawAppBundleId else { return nil }
    // A fresh launch from a windowed process (`just dev` in a terminal)
    // follows its parent instead.
    guard relaunchedApps.isRelaunch(appId)
        || isFreshLaunch(macApp) && workspaceOfParentProcess(of: macApp.pid) == nil
    else { return nil }
    let raw = (try? await macApp.getAxTitle(windowId)) ?? ""
    let name = arrangementStore.ghostWorkspace(
        appId: appId,
        title: normalizedSessionTitle(raw) ?? raw,
        isPlaced: isPlacedAnywhere,
    )
    if name == nil {
        unsafe fputs("mur: \(appId) (re)launched, but no ghost names a workspace for window \(windowId) titled \"\(raw)\"\n", stderr)
    }
    return name.map { Workspace.get(byName: $0) }
}
