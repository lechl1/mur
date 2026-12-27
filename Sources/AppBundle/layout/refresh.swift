import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil

/// mur — the event that arrived while a refresh was already running, kept
/// so exactly one follow-up runs when that refresh finishes. See
/// `scheduleCancellableCompleteRefreshSession`.
@MainActor
private var pendingRefresh: (event: RefreshSessionEvent, preLayout: Bool)? = nil

/// mur — identifies the refresh currently registered in
/// `activeRefreshTask`, so a task that finishes late can tell whether that
/// slot is still its own. `runLightSession` clears the slot from the
/// outside while the task it cancelled is still unwinding; without the id
/// that task's cleanup would clear a NEWER refresh's registration and let
/// two run at once.
@MainActor
private var activeRefreshId: UInt64 = 0

/// mur — COALESCE, DON'T PREEMPT.
///
/// This used to be `activeRefreshTask?.cancel()` followed by a fresh
/// `Task`: every incoming event threw away the refresh in flight. That
/// starves under mur's own feedback loop — a refresh calls `setAxFrame`,
/// macOS answers with `AXMoved` / `AXResized`, those schedule a refresh,
/// which cancels the one still laying windows out, which on its way out
/// emits more frames. Measured on a live session, **every** background
/// refresh ended in `CancellationError`, some after 1ms, so
/// `pruneStackingLayout` never ran: a closed window kept its column and
/// the survivors never grew into the freed space, until any CLI command
/// (which runs a NON-cancellable session) happened to poke the daemon.
/// That is the "closing a window doesn't resize the others" bug, and the
/// same starvation is why a mouse-displaced window used to hang around
/// off-grid.
///
/// So a refresh now runs to completion and anything that arrives meanwhile
/// is remembered as ONE follow-up, which starts when it finishes. The
/// follow-up keeps the newest event, since refreshes are idempotent — the
/// state is recomputed from scratch, not accumulated. The loop terminates
/// because a refresh that changes nothing emits no notifications.
///
/// `runLightSession` still cancels: an explicit command outranks a
/// background refresh, and it re-schedules one on its own way out.
@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) {
    // A refresh asks every app running on the machine
    // (`NSWorkspace.runningApplications`, not behind the seam yet): under
    // the tests it would register the user's own windows. A test that runs
    // a path ending in one (the coordinated restore) lays out itself.
    if isUnitTest { return }
    if activeRefreshTask != nil {
        pendingRefresh = (event, optimisticallyPreLayoutWorkspaces)
        return
    }
    activeRefreshId &+= 1
    let id = activeRefreshId
    activeRefreshTask = Task { @MainActor in
        defer {
            if activeRefreshId == id {
                activeRefreshTask = nil
                if let next = pendingRefresh {
                    pendingRefresh = nil
                    scheduleCancellableCompleteRefreshSession(
                        next.event,
                        optimisticallyPreLayoutWorkspaces: next.preLayout,
                    )
                }
            }
        }
        try checkCancellation()
        await runHeavyCompleteRefreshSession(
            event,
            cancellable: true,
            optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        )
    }
}

@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    cancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) async {
    let state = unsafe signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { unsafe signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    let res = await Result {
        try await $refreshSessionEvent.withValue(event) {
            try await $_isStartup.withValue(event.isStartup) {
                // mur — same fallback as runLightSession: a slow AX
                // (Chromium etc.) shouldn't crash the heavy refresh.
                let nativeFocused: Window?
                do {
                    nativeFocused = try await getNativeFocusedWindow()
                } catch is FocusedWindowTimeoutError {
                    nativeFocused = focus.windowOrNil
                }
                if let nativeFocused { try await debugWindowsIfRecording(nativeFocused) }
                updateFocusCache(nativeFocused)

                if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

                refreshModel()
                try await refresh()
                gcMonitors()

                updateTrayText()
                SecureInputPanel.shared.refresh()
                // mur — one window-server list for both, taken after the
                // apps were asked (`windowLevelCache.swift`).
                try await $windowServerListOfRefresh.withValue(WindowServerListOfRefresh()) {
                    try await normalizeLayoutReason()
                    updateGhostWindows()
                }
                tileWindowsNotExplicitlyFloating()
                if shouldLayoutWorkspaces { try await layoutWorkspaces() }
            }
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(cancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = unsafe signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { unsafe signposter.endInterval(#function, state) }
    activeRefreshTask?.cancel() // Give priority to runSession
    activeRefreshTask = nil
    // mur — the cancelled refresh must not run its own follow-up, and must
    // not clear whatever registers itself next.
    activeRefreshId &+= 1
    pendingRefresh = nil
    return try await $refreshSessionEvent.withValue(event) {
        try await $_isStartup.withValue(event.isStartup) {
            // mur — distinguish "AX timed out" from "really no focused
            // window". On timeout, fall back to the cached `focus` so
            // keybindings keep working when the frontmost app's AX is
            // slow (Chromium, Godot, …).
            let nativeFocused: Window?
            do {
                nativeFocused = try await getNativeFocusedWindow()
            } catch is FocusedWindowTimeoutError {
                nativeFocused = focus.windowOrNil
            }
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused) }
            updateFocusCache(nativeFocused)
            let focusBefore = focus.windowOrNil
            let placementsBefore = currentPlacements()

            refreshModel()
            let result = try await body()
            refreshModel()
            if isRestoringWindowState,
               movedByUser(event, before: placementsBefore, after: currentPlacements())
            {
                endRestoreMode()
            }

            let focusAfter = focus.windowOrNil

            updateTrayText()
            SecureInputPanel.shared.refresh()
            try await layoutWorkspaces()
            if focusBefore != focusAfter {
                focusAfter?.nativeFocus() // syncFocusToMacOs
            }
            scheduleCancellableCompleteRefreshSession(event)
            return result
        }
    }
}

struct RunSessionGuard: Sendable {
    @MainActor
    static var isServerEnabled: RunSessionGuard? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> RunSessionGuard? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(
        file: StaticString = #fileID,
        line: Int = #line,
        column: Int = #column,
        function: String = #function,
    ) -> RunSessionGuard {
        .isServerEnabled ?? dieT("server is disabled", file: file, line: line, column: column, function: function)
    }
    static let forceRun = RunSessionGuard()
    private init() {}
}

@MainActor
func refreshModel() {
    Workspace.garbageCollectUnusedWorkspaces()
    checkOnFocusChangedCallbacks()
    normalizeContainers()
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let serialBefore = MacWindow.registrationSerial
    let mapping = try await MacApp.refreshAllAndGetAliveWindowIds(frontmostAppBundleId: windowSystem.frontmostAppBundleId)
    let aliveWindowIds = mapping.values.flatMap(id).toSet()

    for window in MacWindow.allWindows {
        // mur — registered while the apps were being asked: this answer may
        // predate the window, so it says nothing about it being gone.
        if window.registeredSerial > serialBefore { continue }
        if !aliveWindowIds.contains(window.windowId) {
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windowIds) in mapping {
        for windowId in windowIds {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
        }
    }

    reclaimOrphanedWindows()

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

/// mur — a window mur knows but no workspace it has holds: bound into a
/// workspace that was garbage-collected while the window was on its way
/// there, or left with no parent at all. Nothing lists, lays out or moves
/// it any more — it is out of mur's control while mur still thinks it
/// registered it, so it never registers again. Take it back: into the live
/// workspace of the same name, else the focused one, and into its grid.
@MainActor
func reclaimOrphanedWindows(_ windows: [Window] = MacWindow.allWindows) {
    for window in windows {
        let home: Workspace
        if let current = window.nodeWorkspace {
            let live = Workspace.get(byName: current.name)
            if live === current { continue }
            home = live
        } else if window.parent == nil {
            home = focus.workspace
        } else {
            continue // minimized, fullscreen, a hidden app's or a popup: macOS has it
        }
        unsafe fputs("mur: window \(window.windowId) (\(window.app.name ?? "?")) belonged to no workspace; took it back into \(home.name)\n", stderr)
        window.bind(to: home.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        tryRegisterInStackingLayout(window)
    }
}

func refreshObs(_: AXObserver, element: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    var pid: pid_t = 0
    let isDestroy = notif == kAXUIElementDestroyedNotification as String
    let isCreate = notif == kAXWindowCreatedNotification as String
    if isDestroy || isCreate { unsafe AXUIElementGetPid(element, &pid) }
    Task { @MainActor in
        if !TrayMenuModel.shared.isEnabled { return }
        if isDestroy || isCreate, pid != 0 { await syncWindowsOfApp(pid: pid) }
        scheduleCancellableCompleteRefreshSession(.ax(notif))
    }
}

/// mur — fast path for a window opening or closing: query only the app that
/// reported it, register its new windows, garbage-collect its dead ones and
/// re-layout, instead of waiting for the full refresh to hear back from every
/// app. The full refresh still follows.
///
/// It runs even while a refresh is in flight. It used to be skipped then,
/// and mur's own layout keeps one in flight much of the time (`setAxFrame`
/// → `AXMoved` → refresh), so a new window waited for a refresh that asks
/// every app, and often for the follow-up queued behind it, before it moved
/// into its cell. The skip guarded against that refresh's older answer
/// garbage-collecting the window the fast path had just registered;
/// `registeredSerial` guards against that now.
@MainActor
private func syncWindowsOfApp(pid: pid_t) async {
    let start = Date.now
    var changed = false
    var opened: [WindowId] = []
    var closed: [WindowId] = []
    // mur — an app can still list a window it is closing when it reports
    // it destroyed (and one it is opening may not be listed yet): ask again
    // a beat later before leaving it to the full refresh.
    for delay in syncRetryDelays {
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        guard let (app, ids) = try? await MacApp.refreshAliveWindowIds(ofPid: pid) else { return }
        let alive = ids.toSet()
        for window in MacWindow.allWindows where window.macApp == app && !alive.contains(window.windowId) {
            window.garbageCollect(skipClosedWindowsCache: false)
            closed.append(window.windowId)
            changed = true
        }
        for windowId in ids where Window.get(byId: windowId) == nil {
            if (try? await MacWindow.getOrRegister(windowId: windowId, macApp: app)) != nil {
                changed = true
                opened.append(windowId)
            }
        }
        if changed { break }
    }
    guard changed else { return }
    refreshModel()
    try? await layoutWorkspaces()
    let ms = Int(Date.now.timeIntervalSince(start) * 1000)
    for (ids, what) in [(opened, "opened"), (closed, "closed")] where !ids.isEmpty {
        eprint("mur: \(Date.now.formatted(.iso8601)) window \(ids.map(String.init).joined(separator: ", ")) \(what): laid out \(ms)ms after it was reported")
    }
}

/// When `syncWindowsOfApp` asks the app again if nothing changed yet.
private let syncRetryDelays: [UInt64] = [0, 40_000_000, 120_000_000]

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

/// mur — last (workspace, column, row) of every window that was persisted
/// or considered for persisting. Moves reach the grid by many roads — stacking
/// commands, move-node-to-workspace/monitor, mouse drags, a column closing
/// and compacting — so `layoutWorkspaces` (which they all end in) compares
/// against this instead of every road remembering to call
/// `persistWindowStateSoon`. A restart then restores where windows REALLY were.
@MainActor private var lastPersistedPlacements: [WindowId: String] = [:]

/// Where every window is now: workspace, column and row, or floating.
@MainActor
func currentPlacements() -> [WindowId: String] {
    var current: [WindowId: String] = [:]
    for workspace in Workspace.all {
        for (windowId, span) in workspace.stackingLayout.placements {
            current[windowId] = "\(workspace.name):\(span.lane0):\(span.slot0)"
        }
        for window in workspace.children.filterIsInstance(of: Window.self) {
            current[window.windowId] = "\(workspace.name):floating"
        }
    }
    return current
}

@MainActor
private func persistIfPlacementsChanged() {
    if isRestoringWindowState { return }
    let current = currentPlacements()
    if current == lastPersistedPlacements { return }
    lastPersistedPlacements = current
    persistWindowStateSoon()
}

/// mur — every layout pass gets the next number; the newest is the one
/// that counts (`layoutPassIsStale`).
@MainActor private var layoutPassGeneration: UInt64 = 0
/// The pass the running code belongs to; nil outside `layoutWorkspaces`.
@TaskLocal private var currentLayoutPass: UInt64?

/// mur — a newer layout pass started while this one waited for an app. A
/// pass waits on Accessibility (a window's frame, before hiding it), and
/// passes run outside the refresh queue (`syncWindowsOfApp`, the fill
/// check), so a command's pass can start and finish in between. The old
/// one then carried on with what it had decided before: hiding the
/// windows of the workspace the user had just switched to. A stale pass
/// stops at its next suspension point instead; the newer one has laid out
/// everything from the current state.
@MainActor
func layoutPassIsStale() -> Bool {
    currentLayoutPass.map { $0 != layoutPassGeneration } ?? false
}

@MainActor
func layoutWorkspaces() async throws {
    defer { persistIfPlacementsChanged() }
    try await layOutAndHideWorkspaces()
}

/// `layoutWorkspaces` without saving the placements (the tests' entry).
@MainActor
func layOutAndHideWorkspaces() async throws {
    layoutPassGeneration &+= 1
    try await $currentLayoutPass.withValue(layoutPassGeneration) {
        try await layOutAndHideWorkspacesOfThisPass()
    }
}

@MainActor
private func layOutAndHideWorkspacesOfThisPass() async throws {
    if !TrayMenuModel.shared.isEnabled {
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { $0.unhideFromCorner() }
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
            if layoutPassIsStale() { return }
        }
        return
    }
    let monitors = monitors
    var monitorToOptimalHideCorner: [CGPoint: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + CGPoint(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + CGPoint(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: 2)

        func contains(_ monitor: Monitor, _ point: CGPoint) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.activeWorkspace
        workspace.allLeafWindowsRecursive.forEach { $0.unhideFromCorner() }
        try await workspace.layoutWorkspace()
        if layoutPassIsStale() { return }
    }
    for workspace in Workspace.all where !workspace.isVisible {
        let corner = monitorToOptimalHideCorner[workspace.workspaceMonitor.rect.topLeftCorner] ?? .bottomRightCorner
        // mur — size the tiled windows to their cells BEFORE hiding them. A
        // window sent here keeps its old size while hidden and is only
        // resized once the workspace is visited, so the grid looked misaligned
        // until then. Position stays in the corner; only the size is applied.
        if config.experimentalStackingLayout {
            let slotGap: CGFloat = 0 // gaps are corrected by the real layout on the first visit
            let rect = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
            for windowId in workspace.stackingLayout.zOrder {
                guard let window = Window.get(byId: windowId), window.nodeWorkspace === workspace,
                      let r = workspace.stackingLayout.resolveRect(for: windowId, in: rect, innerGap: slotGap),
                      window.lastAppliedLayoutPhysicalRect?.size != r.size else { continue }
                window.setAxFrame(nil, r.size)
                window.lastAppliedLayoutPhysicalRect = r
            }
        }
        for window in workspace.allLeafWindowsRecursive {
            if layoutPassIsStale() { return }
            if workspace.isVisible { break } // shown while this pass waited
            try await window.hideInCorner(corner)
        }
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
