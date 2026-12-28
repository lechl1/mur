import AppKit
import Common

/// Process-wide window memory store. Persists per (app id, window title)
/// the last `TileSpan` mur placed a window in. Re-loaded from
/// `~/.config/mur/window-memory.json` on first access; written on every
/// `remember(...)` via the explicit `save()` call below.
@MainActor var windowMemory = WindowMemory()

/// Hardcoded list of bundle IDs mur recognizes as terminal emulators.
/// A freshly-opened window of one of these apps gets its own column
/// sized to a fixed fraction of the workspace width — see
/// `terminalLaneFraction(for:)` and the terminal branch in
/// `tryRegisterInStackingLayout`.
@MainActor let recognizedTerminalBundleIds: Set<String> = [
    "com.apple.Terminal",        // Terminal.app
    "com.googlecode.iterm2",     // iTerm2
    "com.mitchellh.ghostty",     // Ghostty
    "net.kovidgoyal.kitty",      // kitty
    "org.alacritty",             // Alacritty
    "io.alacritty",              // Alacritty (older builds)
    "com.github.wez.wezterm",    // WezTerm
    "dev.warp.Warp-Stable",      // Warp
    "co.zeit.hyper",             // Hyper
    "com.raphaelamorim.rio",     // Rio
]

/// Fraction of the lane axis a freshly-opened terminal column occupies:
/// 1/5 on ultrawide monitors (aspect ≥ 2:1), 1/3 otherwise. Because the
/// layout is columnar this is the column WIDTH in landscape and the row
/// HEIGHT in portrait (the axes invert with orientation).
@MainActor
func terminalLaneFraction(for monitor: Monitor) -> CGFloat {
    let r = monitor.visibleRectPaddedByOuterGaps
    let aspect = r.height > 0 ? r.width / r.height : 1
    return aspect >= 2.0 ? 1.0 / 5.0 : 1.0 / 3.0
}

/// mur — phase 1.4 entry point.
///
/// Called from `MacWindow.getOrRegister` after the window has been bound
/// into the tree. When the experimental grid is on, register the window
/// in its workspace's `StackingLayout` too:
///
/// 1. Skip non-managed windows (popups, native fullscreen / minimised /
///    hidden — those keep AeroSpace's existing handling).
/// 2. Recall a previous span via `WindowMemory.recall(appId, title)`.
///    Hit → reuse it (clamped to current shape).
/// 3. Miss → run `placementForNewWindow(focusedLane:)` heuristic.
/// 4. `stackingLayout.place(...)` and persist via `WindowMemory.remember`.
///
/// The window remains bound in the tree as well; that's intentional for
/// phase 1 — `layoutWorkspace` dispatches through grid first when
/// `stackingLayout.isEmpty == false`. The tree binding becomes dormant until
/// phase 3 deletes it.
@MainActor
func tryRegisterInStackingLayout(_ window: Window) {
    guard config.experimentalStackingLayout else { return }
    guard let workspace = window.nodeWorkspace else { return }
    // mur — a window floated before it reached the grid stays floating:
    // `on-window-detected` runs `layout floating` at registration, before
    // this mount, which used to put it in a cell and tile it again.
    guard !explicitlyFloatingWindowIds.contains(window.windowId) else { return }

    // Don't stacking-place macOS-managed special windows. They keep AeroSpace's
    // existing handling via the shim containers.
    switch window.parent?.cases {
        case .macosPopupWindowsContainer,
             .macosMinimizedWindowsContainer,
             .macosFullscreenWindowsContainer,
             .macosHiddenAppsWindowsContainer:
            return
        case .none:
            return
        default:
            break
    }

    // mur — A WINDOW NEVER STARTS FLOATING. It is mounted into the grid
    // right here, synchronously, at the heuristic cell — never parked as a
    // floating window to be mounted "a beat later". That deferral left
    // windows floating whenever the later mount didn't come (a window back
    // from minimize / fullscreen re-registers here with no restore queued),
    // and was only there to avoid a second hop when the async restore found
    // a remembered cell. That hop is avoided at the source instead: outside
    // restore mode a window opened while mur is running keeps this cell
    // (see `openedLaterIds` in `runCoordinatedRestore`).
    // mur — a window `open-layout` launched goes to its template cell, on
    // the template's workspace, instead of through the heuristics.
    let wasPlaced = workspace.stackingLayout.placements[window.windowId] != nil
    let why = claimTemplateCell(window) ? "layout template" : mountInStackingLayout(window, in: workspace)
    if let workspace = window.nodeWorkspace { tileInTreeIfInGrid(window, in: workspace) }
    // mur — which window joined a grid, where and why: a column that keeps
    // halving and filling again is a window coming and going, and only
    // this line says which one. Not the startup batch, that's every window.
    if !isStartup, !wasPlaced, let workspace = window.nodeWorkspace,
       let span = workspace.stackingLayout.placements[window.windowId]
    {
        eprint("mur: \(Date.now.formatted(.iso8601)) window \(window.windowId) (\(window.app.rawAppBundleId ?? "?")) joined \(workspace.name) at lane \(span.lane0) row \(span.slot0): \(why)")
    }
}

/// mur — a window the grid placed must be TILED in the tree too. The
/// inherited dialog heuristic binds a window as floating when it registers
/// at a moment it looks like a dialog (Spotify reports a dialog subrole
/// while its app is hidden or still launching); the grid then mounted it
/// anyway. It rendered tiled, but everything that asks `isFloating` — mouse
/// drag, `resize`, `list-windows` — treated it as a floating window.
@MainActor
func tileInTreeIfInGrid(_ window: Window, in workspace: Workspace) {
    guard window.isFloating, workspace.stackingLayout.placements[window.windowId] != nil else { return }
    window.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
}

/// mur — WINDOWS ALREADY BACK IN THEIR SPOT. A window that registers
/// while mur runs and goes straight back to a spot remembered for it
/// (unparked, a window like it that closed elsewhere, its app's ghost cell)
/// is where it belongs: the coordinated restore leaves it there. In
/// restore mode (`restoreSettle` after mur starts) it used to place it
/// again from the saved file, and a filemanager reopened after mur's
/// reinstall moved twice. Not the startup batch, nor a window macOS
/// reopened at login: those registered on whichever workspace was active.
@MainActor var placedAtItsSpotIds: Set<WindowId> = []

@MainActor
private func markPlacedAtItsSpot(_ window: Window) {
    if !isStartupWindow(window.windowId), !wasReopenedAtLogin(window) { placedAtItsSpotIds.insert(window.windowId) }
}

/// mur — the windows the window server listed when mur started, until the
/// startup scan is over: the startup batch. `isStartup` is a task-local of
/// the startup refresh, and at startup the focused-window lookup and the
/// new-window fast path register windows too, from tasks of their own:
/// such a window counted as opened while mur ran. At the restart of
/// 2026-12-28 two RustRover windows and a Brave one took their app's
/// ghost cells that way, the first one the other's, were marked back in
/// their spot (`placedAtItsSpotIds`), and the startup restore left them
/// there: the RustRover window in column 0 became a row of column 1.
@MainActor var startupBatchIds: Set<WindowId> = []

/// Whether `windowId` registers as part of the startup batch.
@MainActor
func isStartupWindow(_ windowId: WindowId) -> Bool {
    isStartup || startupBatchIds.contains(windowId)
}

/// mur — windows registered while mur was already running (not part of the
/// startup batch), waiting for the coordinated restore to look at them.
@MainActor private var openedLaterIds: Set<WindowId> = []

/// Forget a window that died before the restore ran.
@MainActor
func forgetOpenedLater(_ windowId: WindowId) {
    openedLaterIds.remove(windowId)
}

/// Drop a window's parked cell on every workspace: it died, or it came back
/// (possibly on another workspace, where the old anchors mean nothing).
@MainActor
func forgetParkedCell(_ windowId: WindowId) {
    for workspace in Workspace.all { workspace.stackingLayout.forgetParked(windowId) }
}

/// Make a window that was just moved to `workspace` visible there. A tiled
/// window gets a cell in the grid. A floating window keeps its old screen coordinates, which on another
/// monitor are somewhere else entirely, so it is pulled onto this monitor.
/// No-op while the grid is off.
@MainActor
func mountMovedWindowInGrid(_ window: Window, in workspace: Workspace) {
    guard config.experimentalStackingLayout else { return }
    if window.isFloating {
        recenterIfOffMonitor(window, in: workspace)
        return
    }
    _ = mountInStackingLayout(window, in: workspace)
}

@MainActor
private func recenterIfOffMonitor(_ window: Window, in workspace: Workspace) {
    let windowId = window.windowId
    Task { @MainActor in
        guard let window = Window.get(byId: windowId), let workspace = window.nodeWorkspace,
              let rect = try? await window.getAxRect() else { return }
        let mon = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
        let c = rect.center
        if c.x >= mon.topLeftX, c.x <= mon.topLeftX + mon.width,
           c.y >= mon.topLeftY, c.y <= mon.topLeftY + mon.height { return }
        window.setAxFrame(
            CGPoint(x: mon.topLeftX + (mon.width - rect.width) / 2, y: mon.topLeftY + (mon.height - rect.height) / 2),
            rect.size,
        )
    }
}

/// The placement decision itself — see `tryRegisterInStackingLayout`.
/// Returns why the window went where it did, for the log.
@MainActor
private func mountInStackingLayout(_ window: Window, in workspace: Workspace) -> String {
    // IMPORTANT: this runs from MacWindow.getOrRegister during startup
    // heavy refresh, when EVERY existing window is processed. Any AX
    // call we make here can block the entire daemon if a single app's
    // AX is unresponsive. So this function is strictly sync — no
    // `await`, no AX reads beyond what `window.app.rawAppBundleId`
    // (cached) and `stackingLayout.placements` (in-memory) need.
    //
    // Consequence: WindowMemory is keyed by (appId, "") at registration
    // time — per-app memory, not per-window-title. Title precision is
    // restored when the user explicitly places via `mur stacking-place`,
    // `mur stacking-move`, or `mur stacking-resize`, which run outside the
    // startup hot path and can safely await window.title there.
    let appId = window.app.rawAppBundleId ?? ""
    let shape = workspace.stackingLayout.shape

    // mur — a window back from ⌘H / minimize / fullscreen goes back where it
    // was, not where a new window would go.
    let unparked = workspace.stackingLayout.unpark(window.windowId)
    forgetParkedCell(window.windowId)
    if unparked {
        markPlacedAtItsSpot(window)
        return "back to where it was"
    }

    // mur — a window like one that closed here while the user was elsewhere
    // (an app restarting) takes that window's spot (`ClosedElsewhere`).
    if placeReturningWindow(window.windowId, in: workspace) {
        markPlacedAtItsSpot(window)
        return "back to where a window like it closed"
    }

    // mur — recognized terminals open in their OWN column at a fixed
    // width fraction (1/3, or 1/5 on ultrawide), independent of the
    // generic placement heuristic and window memory. Applied fresh on
    // every open, so window memory is intentionally bypassed here.
    if !appId.isEmpty && recognizedTerminalBundleIds.contains(appId) {
        let layout = workspace.stackingLayout
        let used = layout.usedLanes
        let existingWidths = used.map { layout.laneWeight(lane: $0) }
        let lane: Int
        if used.isEmpty {
            lane = 0
        } else {
            let next = (used.last ?? -1) + 1
            lane = next < layout.shape.lanes ? next : layout.appendLane()
        }
        layout.place(window.windowId, at: .soleSlot(lane: lane))
        if let placed = layout.placements[window.windowId] {
            // Absolute width so a lone terminal renders centered at 1/3
            // (fit-or-center), matching naru's carousel-disabled feel — or
            // an equal share when the columns already there fill the screen.
            layout.setLaneAbsoluteWidth(
                StackingLayout.widthForNewColumn(
                    natural: terminalLaneFraction(for: workspace.workspaceMonitor),
                    existing: existingWidths,
                ),
                lane: placed.lane0,
            )
        }
        return "terminal"
    }

    // mur — a window of an app that had a window here before (the app
    // restarted) goes back to that window's spot in the saved arrangement,
    // beside the same neighbours — not under whichever column has focus.
    // Not a window `mur launch` started: the user asked for a new one here.
    if !launchedWindowIds.contains(window.windowId), let cell = arrangementStore.takeGhostCell(
        appId: appId,
        title: lastKnownWindowTitles[window.windowId].map { normalizedSessionTitle($0) ?? $0 },
        workspace: workspace.name, windowId: window.windowId,
        isPlaced: { workspace.stackingLayout.placements[$0] != nil },
    ), workspace.stackingLayout.placeBeside(window.windowId, cell) {
        markPlacedAtItsSpot(window)
        return "its app's ghost cell"
    }

    // Place heuristically for now (sync, no title). The PRECISE per-title
    // cell is restored asynchronously by
    // `restoreWindowStateOnRegister(_:)`, which can await the window title
    // off this hot path. Anchor the heuristic to the focused tiled window's
    // lane if any (cached `focus`, sync).
    _ = shape
    let focusedLane = focus.windowOrNil
        .flatMap { workspace.stackingLayout.placements[$0.windowId]?.lane0 }
    let layout = workspace.stackingLayout
    let usedBefore = layout.usedLanes
    let existingWidths = usedBefore.map { layout.laneWeight(lane: $0) }
    let span = layout.placementForNewWindow(focusedLane: focusedLane)
    layout.place(window.windowId, at: span)
    // A new column (not a new row) beside columns that fill the screen
    // takes an equal share instead of squeezing in at its stale width.
    if layout.usedLanes.count > usedBefore.count, let placed = layout.placements[window.windowId] {
        layout.setLaneAbsoluteWidth(
            StackingLayout.widthForNewColumn(natural: layout.laneWeight(lane: placed.lane0), existing: existingWidths),
            lane: placed.lane0,
        )
    }
    return focusedLane.map { "new window, beside focused lane \($0)" } ?? "new window"
}

/// Windows awaiting a coordinated restore, and the debounced task that runs
/// it. Restore is batched (not per-window) so a whole workspace — including
/// multi-row columns — is reconstructed together; see `runCoordinatedRestore`.
@MainActor var pendingRestoreIds: Set<WindowId> = []
@MainActor private var coordinatedRestoreTask: Task<Void, Never>?

/// Queue `window` for a coordinated restore of its remembered state.
///
/// Restoring windows ONE BY ONE is broken for multi-row columns: `place()`
/// compacts slots after every call, so a window restored to slot 2 of an
/// otherwise-empty column is renumbered to slot 0, and the real slot-0
/// window then collides with it. Instead we collect all just-registered
/// windows (debounced — startup registers them in a tight loop) and rebuild
/// each workspace's grid at once, preserving relative lane/row order.
@MainActor
func restoreWindowStateOnRegister(_ window: Window) {
    guard config.experimentalStackingLayout, needsCoordinatedRestore(window) else { return }
    // Placed from a layout template: that cell is the one the user asked for.
    if templatePlacedIds.remove(window.windowId) != nil { return }
    // Back in the spot remembered for it (`placedAtItsSpotIds`).
    if placedAtItsSpotIds.remove(window.windowId) != nil {
        persistWindowStateAfterOpen()
        return
    }
    // Started by `mur launch`: it stays where it opened, not where a window
    // of the same title once was.
    if launchedWindowIds.contains(window.windowId) { return }
    pendingRestoreIds.insert(window.windowId)
    // A window macOS reopened at login is not one the user opened, even
    // though it registered after the startup batch (`wasReopenedAtLogin`).
    if !isStartupWindow(window.windowId), !wasReopenedAtLogin(window) { openedLaterIds.insert(window.windowId) }
    coordinatedRestoreTask?.cancel()
    coordinatedRestoreTask = Task { @MainActor in
        // The 90ms debounce exists for the startup registration loop. Once
        // the first restore has run, a lone new window only needs a beat.
        let debounce: UInt64 = restoreModeDeadline == nil ? 90_000_000 : 15_000_000
        try? await Task.sleep(nanoseconds: debounce)
        if Task.isCancelled { return }
        await runCoordinatedRestore()
    }
}

/// mur — whether a just-registered window goes through the coordinated
/// restore. Not a popup: it never gets a tile, so there is nothing to
/// restore, and a browser's hover bubble registers several times a second —
/// each run used to save the window memory, restart the persist ladder and
/// lay out and refresh everything.
@MainActor
func needsCoordinatedRestore(_ window: Window) -> Bool {
    !(window.parent is MacosPopupWindowsContainer)
}

/// Whether a coordinated restore has anything to do. The first one always
/// runs (it starts restore mode and relaunches the saved terminal
/// sessions); a later one with no window left to restore is skipped.
func coordinatedRestoreHasWork(batch: Set<WindowId>, isFirst: Bool) -> Bool {
    isFirst || !batch.isEmpty
}

/// The pending windows the coordinated restore may put in the grid: not the
/// ones nobody can see (`ghostWindowIds`). The refresh that registered them
/// has already parked those out of their tile, and the restore re-tiles
/// every window it handles — a window drawn transparent or 0×0 (Dimify's
/// closed settings window) then held a row, and the window it shared the
/// column with filled only half of it.
@MainActor
func windowsToRestore(_ pending: Set<WindowId>) -> Set<WindowId> {
    pending.subtracting(ghostWindowIds)
}

/// Rebuild the grid for every pending window from `WindowMemory`, preserving
/// each column's relative row order. For each destination workspace the
/// tiled windows are grouped by their stored lane, the distinct lanes are
/// ranked to contiguous columns, and within each lane the windows are sorted
/// by their stored slot and placed at contiguous rows — so multi-row columns
/// come back exactly. Floating windows are re-floated; first-seen windows
/// (no memory) keep their heuristic placement, remembered by real title.
@MainActor
private func runCoordinatedRestore() async {
    // A window floated on purpose (by the user, a rule, or from the start:
    // an alert, a window of one width) is no window to restore: the
    // restore bound it back as tiled into its saved cell, and TailRemote,
    // floated as it registered, came back as a row at every restart.
    let ids = windowsToRestore(pendingRestoreIds).filter { id in
        guard explicitlyFloatingWindowIds.contains(id) else { return true }
        forgetOpenedLater(id)
        return false
    }
    pendingRestoreIds = []
    guard coordinatedRestoreHasWork(batch: ids, isFirst: restoreModeDeadline == nil) else { return }

    // mur — RESTORE IS A WINDOW OF TIME, NOT ONE BATCH (naru's
    // `RESTORE_SETTLE`). The first coordinated restore is the startup batch —
    // every pre-existing window registered in one loop, debounced into a
    // single run — but the windows mur is *waiting* for map much later: the
    // terminals mur itself relaunches take seconds to appear, and a browser
    // reopening its tabs can be slower still. Treating only the first batch
    // as "startup" strands every one of those on whatever workspace happened
    // to be active. So restore mode stays on for `restoreSettle` after the
    // first batch, and ends early once every remembered window has been
    // claimed (nothing left to steer).
    if restoreModeDeadline == nil {
        restoreModeDeadline = Date.now.addingTimeInterval(restoreSettle)
        unclaimedRestoreEntries = arrangementStore.entryCount > 0
            ? arrangementStore.entryCount : windowMemory.tiledEntryCount()
    }
    let isStartupRestore = unclaimedRestoreEntries > 0
        && Date.now < (restoreModeDeadline ?? .distantPast)
    if !isStartupRestore { restoredThisRun = [:] }

    struct Tiled {
        let window: Window
        // By name: the workspace is looked up when the window is moved, not
        // here. Every window below awaits its title, and a refresh in one of
        // those awaits garbage-collects a workspace that is still empty —
        // any one not in `persistent-workspaces` — so the window was bound
        // into a workspace mur no longer had and dropped out of its control.
        let workspace: String
        let lane: Int
        let slot: Int
        // The width its column had in the saved arrangement, if it has one.
        var width: CGFloat?
        // Its row's saved weight, likewise.
        var height: CGFloat?
        // Its entry in the saved arrangement, for where the windows already
        // on the workspace were relative to it.
        var entry: ArrangedWindow?
    }
    // Remembered cells still up for grabs, per app — see the fallback below.
    var appSpanPool: [String: [StoredWindowState]] = [:]
    var tiled: [Tiled] = []
    // Synthetic lanes for windows sent to their app's workspace without a
    // remembered cell: high enough to rank after every real lane.
    let unrankedLaneBase = Int.max - 1000
    var unrankedCount = 0

    // The saved arrangement's entries are claimed for the whole batch at
    // once (`claimAll`): every exact match before any app guess.
    var identities: [(WindowId, ArrangedWindow)] = []
    var claimable: [Window] = []
    for id in ids {
        guard let window = Window.get(byId: id), window.nodeWorkspace != nil,
              !(openedLaterIds.contains(id) && (!isStartupRestore || newInstanceWindowIds.contains(id))) else { continue }
        claimable.append(window)
    }
    // A terminal's conversation picks its own row (`claudeSession`).
    let conversations = await claudeSessionsOfTerminals(claimable)
    for window in claimable {
        identities.append((window.windowId, await arrangedWindow(window, claudeSession: conversations[window.windowId])))
    }
    var claims: [WindowId: ArrangementStore.Claim] = [:]
    for (i, claim) in arrangementStore.claimAll(identities.map(\.1)).enumerated() {
        if let claim { claims[identities[i].0] = claim }
    }

    for id in ids {
        guard let window = Window.get(byId: id), let curWs = window.nodeWorkspace else {
            forgetOpenedLater(id)
            continue
        }
        let openedLater = openedLaterIds.remove(id) != nil
        let appId = window.app.rawAppBundleId ?? ""
        let title = (try? await window.title) ?? ""
        let shape = curWs.stackingLayout.shape
        // mur — a window the user opened while mur is running was mounted
        // into the grid the moment it registered. Outside restore mode it
        // stays in that cell: re-placing it from memory now would move it a
        // second time — the "new window jumps across the screen". Just
        // remember where it is, by its real title.
        // Likewise in restore mode for a window that raised its app's count
        // above what mur waits for (`AppInstanceCounts`): a ⌘N terminal in
        // a saved repo matched a saved terminal and was moved away.
        let isNewInstance = newInstanceWindowIds.remove(id) != nil
        if openedLater, !isStartupRestore || isNewInstance {
            if let span = curWs.stackingLayout.placements[id] {
                windowMemory.remember(appId: appId, title: title, workspace: curWs.name, shape: shape, span: span)
            }
            continue
        }
        // mur — A TERMINAL'S TITLE IS NOT AN IDENTITY. Ghostty (with shell
        // integration, and claude on top of it) rewrites the title as work
        // progresses — "◐ Empty columns cleanup" one minute, something else
        // the next — so title-keyed memory misses on almost every restart
        // and the window lands wherever the heuristic puts it: the "windows
        // keep changing position after restore" symptom. The cwd is stable
        // across restarts, so for terminals prefer the remembered session's
        // span. Each terminal in a cwd claims its OWN saved session (title
        // match first, then screen order — `claimTerminalSession`): handing
        // two terminals in one repo the same cell stacked them as rows of
        // one column on every restart, moving them around.
        // The saved arrangement (relative positions) comes first: its column
        // and row are ranks, which is exactly what the rebuild below wants.
        // The absolute-index memories are only the fallback for a window it
        // has never seen.
        var recalled: StoredWindowState?
        // Whether `recalled` names THIS window (title / terminal session)
        // or just a cell its app used to have (the pool below).
        var isAppPoolGuess = false
        var savedWidth: CGFloat?
        var savedHeight: CGFloat?
        var savedEntry: ArrangedWindow?
        if let spot = claims[id] {
            savedEntry = spot.entry
            recalled = StoredWindowState(
                floating: false,
                span: .single(lane: spot.path.column, slot: spot.path.row),
                workspace: spot.workspace,
            )
            isAppPoolGuess = spot.isAppGuess
            savedWidth = spot.width
            savedHeight = spot.height
        }
        if recalled == nil, sessionRestoreTerminalBundleIds.contains(appId),
           // `resolveTerminalCwd`, not `window.cwd`: a session mur itself
           // relaunched may not have published AXDocument yet (its shell
           // hasn't reached the prompt; a `-e claude` one never did). Asking the window
           // alone leaves mur's own restored terminals unidentifiable — they
           // miss their session, fall through to the heuristic, and land in
           // whatever workspace happens to be active. Resolving through the
           // spawn record hands them back their remembered workspace + cell.
           let cwd = await resolveTerminalCwd(window),
           let session = claimTerminalSession(cwd: cwd, title: title)
        {
            recalled = StoredWindowState(floating: false, span: session.span, workspace: session.workspace)
        }
        if recalled == nil { recalled = windowMemory.recall(appId: appId, title: title, shape: shape) }
        // Title miss and no terminal session: fall back to this app's
        // remembered cells, handed out in order so N windows of one app
        // keep their relative columns instead of scattering.
        if recalled == nil {
            let pool = appSpanPool[appId] ?? windowMemory.recallTiledByApp(appId: appId, shape: shape)
            if let next = pool.first {
                appSpanPool[appId] = Array(pool.dropFirst())
                recalled = next
                isAppPoolGuess = true
            } else {
                appSpanPool[appId] = []
            }
        }
        guard let state = recalled else {
            // mur — UNRECOGNISED, BUT NOT NECESSARILY NEW. On the startup
            // batch every window was just registered into whichever
            // workspace happened to be active (macOS has no workspaces to
            // read back), so leaving an unrecognised window where it sits
            // strands it there — that's the "windows jump back to the first
            // workspace" symptom, and it hits exactly the windows mur can't
            // key: an app that rewrote its title with no remembered cell
            // left to hand out. Send it to the workspace its app lives in
            // instead; `lane: .max` ranks it after the recognised windows,
            // into the first free column there.
            //
            // Startup only. A window opened later really is new, and the
            // user opened it on the workspace they're looking at.
            if isStartupRestore, !openedLater,
               let home = windowMemory.dominantWorkspace(appId: appId, shape: shape),
               home != curWs.name
            {
                // Distinct synthetic lanes so two unrecognised windows get a
                // column each instead of becoming two rows of one column.
                tiled.append(Tiled(
                    window: window,
                    workspace: home,
                    lane: unrankedLaneBase + min(unrankedCount, 999),
                    slot: 0,
                ))
                unrankedCount += 1
                continue
            }
            // First-seen — keep the heuristic placement, remember it by title.
            if let span = curWs.stackingLayout.placements[id] {
                windowMemory.remember(appId: appId, title: title, workspace: curWs.name, shape: shape, span: span)
            }
            continue
        }
        // Claimed one of the remembered windows — restore mode ends as soon
        // as there are none left to steer, without waiting out `restoreSettle`.
        unclaimedRestoreEntries -= 1
        // mur — A NEW WINDOW JOINS THE WORKSPACE IT OPENED ON. Only restore
        // steers a window to its remembered workspace (macOS can't tell mur
        // where it was). After that, a window the user opens is new: moving
        // it to wherever its app or title was last seen made it vanish from
        // the workspace on screen the moment it appeared. Even in restore
        // mode, a window that opened after the startup batch is only steered
        // on a match that names it (title / terminal session) — those are
        // what mur is waiting for — never on a guess from its app's pool.
        let steer = isStartupRestore && !(openedLater && isAppPoolGuess)
        let targetWs = (steer && !state.workspace.isEmpty && state.workspace != curWs.name)
            ? state.workspace : curWs.name
        tiled.append(Tiled(
            window: window, workspace: targetWs, lane: state.span.lane0, slot: state.span.slot0,
            width: savedWidth, height: savedHeight, entry: savedEntry,
        ))
    }

    // Reconstruct each workspace's columns/rows from the tiled windows.
    for (name, batch) in Dictionary(grouping: tiled, by: \.workspace) {
        let workspace = Workspace.get(byName: name)
        let layout = workspace.stackingLayout
        // mur — A LATE WINDOW GOES BACK INTO ITS PLACE, NOT AT THE END. A
        // window that maps after the first restore pass (a slow app, a
        // terminal mur relaunched) used to open a new column after the ones
        // already restored, even when it was saved between them or as a row
        // of one of them. While restore lasts, the windows restored here
        // before are rebuilt with it, all ranked by their saved positions.
        let batchIds = Set(batch.map { $0.window.windowId })
        var group = batch
        if isStartupRestore {
            for (id, spot) in restoredThisRun where spot.workspace == name && !batchIds.contains(id) {
                guard let window = Window.get(byId: id), window.nodeWorkspace === workspace,
                      layout.placements[id] != nil else { continue }
                group.append(Tiled(
                    window: window, workspace: name, lane: spot.lane, slot: spot.slot,
                    width: spot.width, height: spot.height, entry: spot.entry,
                ))
            }
            for t in batch {
                restoredThisRun[t.window.windowId] = RestoredSpot(
                    workspace: name, lane: t.lane, slot: t.slot, width: t.width, height: t.height, entry: t.entry,
                )
            }
        }
        // mur — snapshot the width of every column that was already here
        // (keyed by a window in it), BEFORE the detach below: detaching a
        // just-mounted window closes its column, which hands its width to
        // these survivors. Outside startup they get exactly these widths
        // back — a window joining must not reset its neighbours.
        // Every window on screen before this batch counts, the ones an
        // earlier batch of this run restored (`restoredThisRun`) too: they
        // are rebuilt with it, but their columns are on screen, and a late
        // window restored as a row of one took its own saved width for it.
        let groupIds = Set(group.map { $0.window.windowId })
        var existingWidthById: [WindowId: CGFloat] = [:]
        var existingLaneWidths: [Int: CGFloat] = [:]
        for (id, span) in layout.placements where !batchIds.contains(id) {
            existingWidthById[id] = layout.laneWeight(lane: span.lane0)
            existingLaneWidths[span.lane0] = layout.laneWeight(lane: span.lane0)
        }
        // Detach every window from wherever it is (incl. other workspaces).
        for t in group {
            t.window.nodeWorkspace?.stackingLayout.remove(t.window.windowId)
            // Tiled in the tree as well (see `tileInTreeIfInGrid`).
            if t.window.nodeWorkspace != workspace || t.window.isFloating {
                t.window.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            }
        }
        // mur — EACH WINDOW GOES WHERE IT WAS RELATIVE TO ALL THE OTHERS
        // (`placeRestoredGroup`): the windows of the group by their saved
        // columns and rows, and the windows already on the workspace by what
        // the saved entry remembers of them. Ranking the group into the free
        // lanes put every restored window right of the ones already there.
        placeRestoredGroup(
            group.map { RestoredWindow(id: $0.window.windowId, lane: $0.lane, slot: $0.slot, entry: $0.entry, width: $0.width) },
            in: layout,
            relativeToPlaced: { entry in
                arrangementStore.relativeToPlaced(entry, workspace: name, isPlaced: { layout.placements[$0] != nil && !groupIds.contains($0) })
            },
        )
        // Rows get their saved heights back, in a column where every row
        // has one (a newcomer without one would get an arbitrary share).
        let savedHeightById = Dictionary(
            group.compactMap { t in t.height.map { (t.window.windowId, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        for lane in layout.usedLanes {
            let heights = layout.windows(in: lane).compactMap { savedHeightById[$0] }
            if heights.count == layout.slotCount(in: lane), heights.count > 1 {
                layout.setSlotWeights(lane: lane, weights: heights)
            }
        }
        // mur — set every column's width outright. `place()` rebalances
        // lane weights as each window arrives, and that drift COMPOUNDS over
        // restarts (each restore re-places everything) until the columns
        // render as slivers — 9% of the screen for a terminal, and counting.
        //
        // A column the saved arrangement knows gets the width it had when
        // it was saved: a column the user widened stays wide across mur's
        // restart (depot reinstalling it) and its windows' apps restarting.
        // Absolute, so nothing compounds. A column it doesn't know starts
        // from the defaults: a terminal column at its fixed fraction,
        // everything else at the default column width.
        //
        // That reset is for the startup batch only. Later, the group is the
        // window(s) that just opened: columns that were already on screen
        // keep their widths, and only a brand-new column gets a default —
        // an equal share if the others already fill the screen, so a
        // full-width terminal plus a new one ends up 50/50, not 1/3 each.
        let savedWidthById = Dictionary(
            group.compactMap { t in t.width.map { (t.window.windowId, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        //
        // A window restored INTO a column that already has a window keeps
        // that column's width (height in portrait): its saved width used
        // to replace the one on screen. Only if that is less than the
        // window's minimum (`minimumSizes`, `minimum-window-width`) does
        // the column grow, as far as the minimum, taking the room from the
        // others (`laneExtents`, at render).
        for lane in layout.usedLanes {
            let ids = layout.windows(in: lane)
            if let width = restoredLaneWidth(ids, onScreen: existingWidthById, saved: savedWidthById) {
                layout.setLaneAbsoluteWidth(width, lane: lane)
                continue
            }
            let hasTerminal = ids.contains {
                recognizedTerminalBundleIds.contains(Window.get(byId: $0)?.app.rawAppBundleId ?? "")
            }
            let natural = hasTerminal ? terminalLaneFraction(for: workspace.workspaceMonitor) : StackingLayout.defaultColumnWidth
            layout.setLaneAbsoluteWidth(
                isStartupRestore
                    ? natural
                    : StackingLayout.widthForNewColumn(natural: natural, existing: Array(existingLaneWidths.values)),
                lane: lane,
            )
        }
    }

    windowMemory.save()

    // Record/refresh each terminal's session (cwd + position + claude) so a
    // future restart can restore — and, once, relaunch any saved session
    // whose window is gone (gated by experimental-session-restore).
    // Persist the whole layout (and every terminal's session) on a short
    // ladder — a window that just opened publishes its cwd late.
    persistWindowStateAfterOpen()
    if !didAttemptSessionRelaunch {
        didAttemptSessionRelaunch = true
        relaunchMissingTerminalSessions()
    }

    // Apply the new grid now. The refresh below is coalesced behind any
    // refresh already in flight (up to an AX deadline), and the window would
    // sit where the app opened it until that finished.
    if !isStartupRestore { try? await layoutWorkspaces() }
    scheduleCancellableCompleteRefreshSession(.ax("restore-window-state"))
}

/// mur — where each window the restore placed was saved, while restore
/// mode lasts: a later batch for the same workspace is rebuilt together
/// with these, so it lands between them instead of after them.
private struct RestoredSpot {
    let workspace: String
    let lane: Int
    let slot: Int
    let width: CGFloat?
    let height: CGFloat?
    let entry: ArrangedWindow?
}

@MainActor private var restoredThisRun: [WindowId: RestoredSpot] = [:]

/// One-shot guard: relaunch missing terminal sessions only on the first
/// (startup) coordinated restore, never on later window-open batches.
@MainActor private var didAttemptSessionRelaunch = false

/// mur — how long after the first coordinated restore a window that maps is
/// still treated as part of the restore rather than as one the user just
/// opened. Ported from naru's `RESTORE_SETTLE`: generous, because the
/// windows mur is waiting for are the slow ones — a terminal mur relaunched
/// with `claude --resume`, a browser reopening a session of tabs.
@MainActor let restoreSettle: TimeInterval = 60

/// When restore mode ends, and how many remembered windows are still
/// unclaimed. `nil` deadline = no coordinated restore has run yet. Restore
/// mode is over at the deadline OR once nothing is left to steer, whichever
/// comes first — see `isStartupRestore` in `runCoordinatedRestore`.
@MainActor private var restoreModeDeadline: Date?

/// For the tests: restore mode over (saves merge, as they do then), or
/// not started yet (as every test begins).
@MainActor
func setRestoreModeOverForTests(_ over: Bool) { restoreModeDeadline = over ? .distantPast : nil }
@MainActor private var unclaimedRestoreEntries = 0

/// For the tests: a mur that has restored nothing yet. What an earlier
/// test queued is dropped, the save ladder too (it would save into the
/// next test's stores), and no terminal session is relaunched.
@MainActor
func resetCoordinatedRestoreForTests() {
    coordinatedRestoreTask?.cancel()
    coordinatedRestoreTask = nil
    persistWindowStateTask?.cancel()
    persistWindowStateTask = nil
    pendingRestoreIds = []
    openedLaterIds = []
    restoredThisRun = [:]
    unclaimedRestoreEntries = 0
    restoreModeDeadline = nil
    didAttemptSessionRelaunch = true
}

/// For the tests: until the queued coordinated restore has run.
@MainActor
func coordinatedRestoreFinished() async {
    await coordinatedRestoreTask?.value
}

/// True until the startup restore has run and every remembered window has
/// been claimed (or `restoreSettle` ran out). Persisting in that window would
/// overwrite the remembered workspaces with wherever startup parked windows.
@MainActor
var isRestoringWindowState: Bool {
    guard let deadline = restoreModeDeadline else { return true }
    return unclaimedRestoreEntries > 0 && Date.now < deadline
}

/// mur — the user moved a window while restore mode was on: they have taken
/// over the screen, so restore mode ends and the move is saved like any
/// other. Restore mode keeps the saved arrangement from being overwritten
/// by a half-restored screen, and it lasts up to `restoreSettle` — so it
/// also dropped every move made in that minute, and the next restart put
/// those windows back where they had been. No-op before the first restore.
@MainActor
func endRestoreMode() {
    guard restoreModeDeadline != nil else { return }
    unclaimedRestoreEntries = 0
}

/// Whether a session moved a window on the user's behalf: one they started
/// (hotkey, menu, CLI) that changed where a window is. A refresh macOS
/// started, or a command that only asked, moves nothing of theirs.
func movedByUser(_ event: RefreshSessionEvent, before: [WindowId: String], after: [WindowId: String]) -> Bool {
    switch event {
        case .hotkeyBinding, .menuBarButton, .socketServer: before != after
        default: false
    }
}

// MARK: - Persisting window state

/// mur — persist EVERYTHING mur needs to rebuild this screen after a
/// restart: each tiled window's cell (`WindowMemory`, keyed by app +
/// title; floating is never persisted), plus each terminal's session
/// (cwd + span, `TerminalSessionStore`).
///
/// Individual commands remember the window they acted on, but a move or a
/// resize renumbers the SIBLINGS' slots too, and a window that just opened
/// can't report its cwd yet. Sweeping the whole layout — after windows open
/// and after every move — keeps the on-disk state matching the screen
/// instead of drifting from it.
@MainActor private var persistWindowStateTask: Task<Void, Never>?

/// mur — runs `work` one at a time, never cancelled by a new request: a
/// request while it runs queues ONE follow-up run, as the refresh loop
/// does. Cancelling a running sweep made every later `window.title` in it
/// answer "" (the Task was cancelled), and the sweep went on to save
/// entries keyed by a blank title, turning the real ones into ghosts.
@MainActor
final class CoalescingRunner {
    private let work: @MainActor () async -> Void
    private var running: Task<Void, Never>?
    private var queued = false

    init(_ work: @escaping @MainActor () async -> Void) { self.work = work }

    func request() {
        if running != nil {
            queued = true
            return
        }
        running = Task { @MainActor in
            repeat {
                queued = false
                await work()
            } while queued && !Task.isCancelled
            running = nil
        }
    }

    /// Wait for the run in flight (and its follow-up), if any.
    func waitIdle() async {
        while let task = running { await task.value }
    }
}

@MainActor private let persistSweep = CoalescingRunner { await persistWindowStateNow() }

/// How long after the last move or resize the full sweep runs. The layout
/// is saved at once (`persistLayoutSoon`); the sweep only refreshes what
/// identifies each window (titles, cwds, Claude conversations), which a
/// move doesn't change, so a burst of moves costs one.
let fullSweepAfterLayoutChange: UInt64 = 5_000_000_000

/// mur — SAVED AFTER EVERY MOVE AND RESIZE (see AGENTS.md). The layout is
/// saved at the end of this main-actor turn (`persistLayoutSoon`), and a
/// full sweep follows `fullSweepAfterLayoutChange` after the last call.
/// Safe to call from every command. Only the sweep's wait is cancelled: a
/// sweep already running finishes, and one more follows it
/// (`CoalescingRunner`).
@MainActor
func persistWindowStateSoon() {
    persistLayoutSoon()
    persistWindowStateTask?.cancel()
    persistWindowStateTask = Task { @MainActor in
        try? await Task.sleep(nanoseconds: fullSweepAfterLayoutChange)
        if Task.isCancelled { return }
        persistSweep.request()
    }
}

@MainActor private var layoutSavePending = false

/// The layout save of `persistLayoutNow`, once per main-actor turn however
/// many moves it made. Before the first full sweep there is nothing to
/// save the windows under: it asks for one.
@MainActor
func persistLayoutSoon() {
    if layoutSavePending { return }
    layoutSavePending = true
    Task { @MainActor in
        layoutSavePending = false
        if !persistLayoutNow() { persistSweep.request() }
    }
}

/// mur — SAVE WHERE EVERY WINDOW IS, WITHOUT ASKING ANY APP. A move or a
/// resize changes where windows are and how big, never what they are, so
/// this saves the window memory and the arrangement under what the last
/// sweep read (`cachedWindowStateSnapshot`): no Accessibility read, no
/// Claude scan, no file rewritten that didn't change. The full sweep
/// read every title and ran the Claude scan (`pgrep`, `lsof`, the
/// transcripts) for each burst of moves, and skipped the arrangement
/// whenever that scan missed its deadline: a move back then went by an
/// older order. Terminal sessions are left to the sweep: only it knows a
/// terminal's conversation, and saving one without would make it a
/// shell. `false` before the first sweep.
@MainActor
@discardableResult
func persistLayoutNow(memory: WindowMemory = windowMemory, arrangement: ArrangementStore = arrangementStore) -> Bool {
    let windows = Workspace.all.flatMap { ws in ws.stackingLayout.placements.keys.compactMap { Window.get(byId: $0) } }
    guard let snapshot = cachedWindowStateSnapshot(windows) else { return false }
    rememberCells(snapshot, in: memory)
    _ = memory.save()
    captureArrangement(snapshot, into: arrangement)
    return true
}

/// Every placed window's cell in the window memory, under its title.
@MainActor
private func rememberCells(_ snapshot: WindowStateSnapshot, in memory: WindowMemory) {
    for workspace in Workspace.all {
        let layout = workspace.stackingLayout
        for (windowId, span) in layout.placements {
            guard let window = Window.get(byId: windowId), let title = snapshot.titles[windowId] else { continue }
            memory.remember(
                appId: window.app.rawAppBundleId ?? "", title: title,
                workspace: workspace.name, shape: layout.shape, span: span,
            )
        }
    }
}

/// Same sweep, repeated on a short ladder. Used right after windows open:
/// a freshly-spawned terminal publishes its cwd (`AXDocument`) well after
/// the window itself exists, so one immediate pass would record the window
/// but not its session — and a session mur never recorded is a session it
/// can't restore, or worse, one it relaunches a duplicate of.
@MainActor
func persistWindowStateAfterOpen() {
    persistWindowStateTask?.cancel()
    persistWindowStateTask = Task { @MainActor in
        for delaySeconds in [1.0, 5.0, 15.0] {
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            if Task.isCancelled { return }
            persistSweep.request()
        }
    }
}

/// Before mur quits: save the screen now. The debounced save of a move made
/// just before (400ms), or the ladder after a window opened (up to 15s),
/// would otherwise die with the process. Not while restore mode is on: the
/// screen is still half-restored.
@MainActor
func persistWindowStateBeforeQuit() async {
    persistWindowStateTask?.cancel()
    saveLastWorkspaces()
    preferredSizeStore.flush() // the sizes picked last survive the quit
    closedElsewhere.flush() // and the windows closed elsewhere last
    if isRestoringWindowState { return }
    await persistSweep.waitIdle()
    await persistWindowStateNow()
}

/// The sweep itself. Every title and cwd is read ONCE, each app bounded by
/// `readDeadline` (`takeWindowStateSnapshot`), so a hung app can't hold the
/// sweep, nor quitting, which waits for it. A cancelled task reads every
/// title as "", so it gives up before saving anything once cancelled
/// (quitting may still cancel). The stores are parameters for the tests.
@MainActor
func persistWindowStateNow(
    memory: WindowMemory = windowMemory,
    arrangement: ArrangementStore = arrangementStore,
    terminals: TerminalSessionStore = terminalSessionStore,
    floats: FloatingWindowStore = floatingWindowStore,
    readDeadline: UInt64 = saveSweepAppDeadline,
) async {
    let windows = Workspace.all.flatMap { ws in ws.stackingLayout.placements.keys.compactMap { Window.get(byId: $0) } }
        + explicitlyFloatingWindows()
    let snapshot = await takeWindowStateSnapshot(windows, deadline: readDeadline)
    if Task.isCancelled { return }
    rememberSweep(snapshot)
    rememberCells(snapshot, in: memory)
    _ = memory.save()
    captureArrangement(snapshot, into: arrangement)
    captureFloatingWindows(snapshot, into: floats)
    if Task.isCancelled { return }
    await captureAllTerminalSessions(snapshot, into: terminals)
}

/// The width a restored column gets, from the windows in it (`ids`): the
/// width on screen of a column a window was already in (`onScreen`, keyed
/// by the windows outside the restore group), else the saved width of a
/// restored window in it, else nil (the defaults). A window restored into
/// a column keeps that column's width; a minimum it can't fit in still
/// wins, at render (`StackingLayout.laneExtents`).
func restoredLaneWidth(_ ids: [WindowId], onScreen: [WindowId: CGFloat], saved: [WindowId: CGFloat]) -> CGFloat? {
    ids.lazy.compactMap { onScreen[$0] }.first ?? ids.lazy.compactMap { saved[$0] }.first
}

/// A window of a restore group: where it was saved (a lane and a slot,
/// compared only with the group's own), and its saved entry.
struct RestoredWindow {
    let id: WindowId
    let lane: Int
    let slot: Int
    let entry: ArrangedWindow?
    let width: CGFloat?
}

/// mur — place a restore group among the windows already in `layout`, one
/// window at a time in saved order (columns left to right, rows top down),
/// each where it was relative to everything placed so far
/// (`placeRelative`): the group's own windows by the order of their saved
/// lanes and slots, the others by what its entry remembers of them
/// (`relativeToPlaced`). A window with nothing to go by (the first, on an
/// empty workspace) opens a column after the others. On an empty workspace
/// this is the old ranking: saved columns in order, saved rows in order.
@MainActor
func placeRestoredGroup(
    _ group: [RestoredWindow],
    in layout: StackingLayout,
    relativeToPlaced: (ArrangedWindow) -> [WindowId: RelativeOffset],
) {
    let laneRank = Dictionary(uniqueKeysWithValues: Set(group.map(\.lane)).sorted().enumerated().map { ($1, $0) })
    var placed: [RestoredWindow] = []
    for t in group.sorted(by: { ($0.lane, $0.slot) < ($1.lane, $1.slot) }) {
        var offsets = t.entry.map(relativeToPlaced) ?? [:]
        for u in placed {
            offsets[u.id] = RelativeOffset(
                lanes: laneRank[u.lane]! - laneRank[t.lane]!,
                slots: u.lane == t.lane ? -1 : 0,
            )
        }
        let width = t.width ?? StackingLayout.defaultColumnWidth
        if !layout.placeRelative(t.id, offsets, laneWeight: width, stripTotal: nil) {
            let lane = (layout.usedLanes.last ?? -1) + 1
            if lane >= layout.shape.lanes { _ = layout.appendLane() }
            layout.place(t.id, at: .soleSlot(lane: lane))
        }
        placed.append(t)
    }
}
