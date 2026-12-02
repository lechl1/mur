import AppKit
import Common

/// mur — windows that hold a tile but can't be seen. Accessibility lists
/// them as ordinary windows, but the window server draws nothing: Dimify
/// keeps its closed "Dimify Settings" window around fully transparent and
/// 0×0, and a window AX still reports after it closed has no window-server
/// entry at all. Tiled, each one reserves an empty column.
///
/// Every full refresh asks the window server which windows are ghosts. A
/// ghost is parked out of the grid and left floating — not an explicit
/// float, so it's no entry in `explicitlyFloatingWindowIds` — and once it
/// is drawn again `tileWindowsNotExplicitlyFloating` tiles it, `unpark`
/// putting it back where it was.
@MainActor var ghostWindowIds: Set<WindowId> = []

/// Smaller than this on either side and nobody can see or use it.
private let ghostMaxSide: CGFloat = 10

/// A window the window server reports as transparent or (next to) no size.
func isGhostFrame(alpha: CGFloat, size: CGSize) -> Bool {
    alpha <= 0 || size.width < ghostMaxSide || size.height < ghostMaxSide
}

/// How long a window may be missing from the window server's list before
/// it counts as a ghost. The window server lists a new window after
/// Accessibility does, and the fast path (`syncWindowsOfApp`) puts it in
/// the grid at once: a full refresh in between took a window that had just
/// opened out of its tile, and its column halved and filled again.
let unlistedGhostGrace: TimeInterval = 1

/// When each candidate was first found missing from the window server's
/// list, while it stays missing.
@MainActor var unlistedSince: [WindowId: Date] = [:]

/// The window-server ids of `candidates` that are ghosts: drawn invisibly,
/// or missing from the window server for `unlistedGhostGrace`. Empty when
/// the window server can't be asked.
@MainActor
func windowServerGhostIds(among candidates: Set<WindowId>, now: Date = .now) -> Set<WindowId> {
    guard !candidates.isEmpty,
          let list = windowServerAllWindows(), // the refresh's one list
          !list.isEmpty
    else { return [] }
    var drawn: Set<WindowId> = []
    var ghosts: Set<WindowId> = []
    for window in list where candidates.contains(window.windowId) {
        let size = window.bounds?.size ?? .zero
        if isGhostFrame(alpha: window.alpha ?? 1, size: size) { ghosts.insert(window.windowId) } else { drawn.insert(window.windowId) }
    }
    let unlisted = candidates.subtracting(drawn).subtracting(ghosts)
    unlistedSince = unlistedSince.filter { unlisted.contains($0.key) }
    for windowId in unlisted where unlistedSince[windowId] == nil { unlistedSince[windowId] = now }
    return ghosts.union(unlisted.filter { now.timeIntervalSince(unlistedSince[$0] ?? now) >= unlistedGhostGrace })
}

/// Park the ghosts among the windows in the workspaces' grids and forget
/// the ones that are drawn again. Runs in every full refresh, before
/// `tileWindowsNotExplicitlyFloating`.
@MainActor
func updateGhostWindows() {
    guard config.experimentalStackingLayout else { return }
    var candidates = ghostWindowIds
    for workspace in Workspace.all { candidates.formUnion(workspace.stackingLayout.placements.keys) }
    applyGhostWindows(windowServerGhostIds(among: candidates))
}

/// `updateGhostWindows` with the window server's answer given.
@MainActor
func applyGhostWindows(_ ghosts: Set<WindowId>) {
    for windowId in ghostWindowIds.subtracting(ghosts) {
        unsafe fputs("mur: \(Date.now.formatted(.iso8601)) window \(windowId) (\(Window.get(byId: windowId)?.app.name ?? "?")) is drawn again; it goes back to its tile\n", stderr)
    }
    ghostWindowIds = ghostWindowIds.intersection(ghosts)
    for workspace in Workspace.all {
        for windowId in Array(workspace.stackingLayout.placements.keys) where ghosts.contains(windowId) {
            guard let window = Window.get(byId: windowId), window.nodeWorkspace === workspace else { continue }
            workspace.stackingLayout.park(windowId)
            _ = window.bindAsFloatingWindow(to: workspace)
            ghostWindowIds.insert(windowId)
            unsafe fputs("mur: \(Date.now.formatted(.iso8601)) window \(windowId) (\(window.app.name ?? "?")) can't be seen; took it out of its tile\n", stderr)
        }
    }
}
