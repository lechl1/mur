import AppKit
import Common

final class MacWindow: Window {
    let macApp: MacApp
    private var prevUnhiddenProportionalPositionInsideWorkspaceRect: CGPoint?
    /// mur — where `hideInCorner` last put the window, while nothing has
    /// moved or resized it since. Hiding it there again writes nothing.
    private var hiddenSpot: HiddenSpot?

    @MainActor
    private init(_ id: UInt32, _ actor: MacApp, lastFloatingSize: CGSize?, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat, index: Int) {
        self.macApp = actor
        super.init(id: id, actor, lastFloatingSize: lastFloatingSize, parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static var allWindowsMap: [UInt32: MacWindow] = [:]
    /// mur — counts registrations. A refresh that queried the apps before a
    /// window registered (through the fast path, `syncWindowsOfApp`) never
    /// saw it, and must not garbage-collect it for that.
    @MainActor static var registrationSerial: UInt64 = 0
    @MainActor private(set) var registeredSerial: UInt64 = 0
    @MainActor static var allWindows: [MacWindow] { Array(allWindowsMap.values) }

    /// mur — registrations in flight: a second caller waits for the first.
    @MainActor private static let registrations = SingleFlight<UInt32>()

    @MainActor
    @discardableResult
    static func getOrRegister(windowId: UInt32, macApp: MacApp) async throws -> MacWindow {
        // mur — the fast path, a full refresh and `getFocusedWindow` ask for
        // the same new window at once. Only one registers it (`SingleFlight`):
        // each used to run every step before the duplicate check, taking a
        // `ClosedElsewhere` record each.
        try await registrations.run(windowId, existing: { allWindowsMap[windowId] }) {
            try await register(windowId: windowId, macApp: macApp)
        }
    }

    @MainActor
    private static func register(windowId: UInt32, macApp: MacApp) async throws -> MacWindow {
        if let existing = allWindowsMap[windowId] { return existing }
        let rect = try await macApp.getAxRect(windowId)
        var workspace: Workspace
        var why: String
        // mur — one more window than its app ever had is a new one: it stays
        // where it opens (`AppInstanceCounts`).
        let isNewInstance = opensNewInstance(appId: macApp.rawAppBundleId)
        if isStartup {
            workspace = (rect?.center.monitorApproximation ?? mainMonitor).activeWorkspace
            why = "startup"
        } else if !isNewInstance, let back = await workspaceOfRelaunchedApp(macApp, windowId: windowId) {
            // mur — an app that just quit and reopened (a depot update):
            // back on the workspace it was on.
            workspace = back
            why = "relaunched app's ghost"
        } else if let parent = workspaceOfParentProcess(of: macApp.pid) {
            // mur — on the workspace of the process that started it.
            workspace = parent
            why = "parent process"
        } else {
            workspace = focus.workspace
            why = "focused"
        }
        // mur — a window like one that closed on another workspace while the
        // user was elsewhere: an app restarting, not the user opening
        // something. Back to that workspace, and later to its spot
        // (`ClosedElsewhere`, `placeReturningWindow`).
        // Only a window that will tile takes one: a popup (Brave's hover
        // bubble, after Brave restarted) took a real window's spot.
        let title = isStartup ? nil : try? await macApp.getAxTitle(windowId)
        let type = try await newWindowType(windowId, macApp)
        // atomic synchronous section, from here: a record taken is used
        if let existing = allWindowsMap[windowId] { return existing }
        if !isStartup, workspace == focus.workspace,
           let spot = takeClosedElsewhereSpot(windowType: type, app: ClosedElsewhere.AppIdentity(macApp), title: title)
        {
            returningWindowSpots[windowId] = spot
            workspace = Workspace.get(byName: spot.workspace)
            why = "a window like it (\"\(title ?? "")\") closed there while you were elsewhere"
        }
        // mur — where a new window went and why, for the "it opened on the
        // wrong workspace" reports: asking mur afterwards can't tell.
        if !isStartup {
            let count = isNewInstance ? ", new window (\(appInstanceCounts.count(macApp.rawAppBundleId ?? "") + 1) open)" : ""
            unsafe fputs("mur: \(Date.now.formatted(.iso8601)) window \(windowId) (\(macApp.rawAppBundleId ?? "?")) opened on \(workspace.name): \(why)\(count)\n", stderr)
        }
        let data = bindingDataForNewWindow(type, workspace, window: nil)
        let window = MacWindow(windowId, macApp, lastFloatingSize: rect?.size, parent: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        allWindowsMap[windowId] = window
        if let title { lastKnownWindowTitles[windowId] = title }
        registrationSerial &+= 1
        window.registeredSerial = registrationSerial
        if let appId = macApp.rawAppBundleId { appInstanceCounts.opened(appId) }
        if isNewInstance { newInstanceWindowIds.insert(windowId) }
        // mur — a window a mur that didn't clean up left parked off screen.
        if isStartup { reclaimParkedWindow(window, rect: rect) }

        try await debugWindowsIfRecording(window)
        if try await !restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) {
            try await tryOnWindowDetected(window)
        }
        // mur — phase 1.4. Mirror the new window into its workspace's
        // StackingLayout when the experimental flag is on. No-op otherwise.
        // Strictly sync — see tryRegisterInStackingLayout's note about the
        // startup hot path and AX reentrancy hazards.
        tryRegisterInStackingLayout(window)
        // mur — restore this window's remembered mode (floating vs tiled,
        // keyed by app + title). Async so it can await the title; corrects
        // the sync heuristic placement above.
        restoreWindowStateOnRegister(window)
        return window
    }

    // var description: String {
    //     let description = [
    //         ("title", title),
    //         ("role", axWindow.get(Ax.roleAttr)),
    //         ("subrole", axWindow.get(Ax.subroleAttr)),
    //         ("identifier", axWindow.get(Ax.identifierAttr)),
    //         ("modal", axWindow.get(Ax.modalAttr).map { String($0) } ?? ""),
    //         ("windowId", String(windowId)),
    //     ].map { "\($0.0): '\(String(describing: $0.1))'" }.joined(separator: ", ")
    //     return "Window(\(description))"
    // }

    func isWindowHeuristic(_ windowLevel: MacOsWindowLevel?) async throws -> Bool { // todo cache
        try await macApp.isWindowHeuristic(windowId, windowLevel)
    }

    func isDialogHeuristic(_ windowLevel: MacOsWindowLevel?) async throws -> Bool { // todo cache
        try await macApp.isDialogHeuristic(windowId, windowLevel)
    }

    func dumpAxInfo() async throws -> [String: Json] {
        try await macApp.dumpWindowAxInfo(windowId: windowId)
    }

    func setNativeFullscreen(_ value: Bool) {
        macApp.setNativeFullscreen(windowId, value)
    }

    func setNativeMinimized(_ value: Bool) {
        macApp.setNativeMinimized(windowId, value)
    }

    // skipClosedWindowsCache is an optimization when it's definitely not necessary to cache closed window.
    //                        If you are unsure, it's better to pass `false`
    @MainActor
    func garbageCollect(skipClosedWindowsCache: Bool) {
        if MacWindow.allWindowsMap.removeValue(forKey: windowId) == nil {
            return
        }
        focusStack.remove(windowId) // mur — see FocusStack
        // mur — a tiled window closing on a workspace the user isn't on was
        // closed by something else: remember it (`ClosedElsewhere`).
        if let closedOn = nodeWorkspace, closedOn != focus.workspace {
            noteClosedElsewhere(self, workspace: closedOn)
        }
        returningWindowSpots.removeValue(forKey: windowId)
        lastKnownWindowTitles.removeValue(forKey: windowId)
        if let appId = macApp.rawAppBundleId { appInstanceCounts.closed(appId) }
        newInstanceWindowIds.remove(windowId)
        // mur — drop the dead window from any workspace's stackingLayout
        // so `compactGaps()` runs and the freed lane / slot collapses.
        if config.experimentalStackingLayout {
            for workspace in Workspace.all where workspace.stackingLayout.placements[windowId] != nil {
                _ = workspace.stackingLayout.remove(windowId)
                eprint("mur: \(Date.now.formatted(.iso8601)) window \(windowId) (\(macApp.rawAppBundleId ?? "?")) closed; its tile on \(workspace.name) is gone")
            }
        }
        forgetMinimizeState(of: windowId)
        explicitlyFloatingWindowIds.remove(windowId)
        ghostWindowIds.remove(windowId)
        aspectLocks.removeValue(forKey: windowId)
        forgetOpenedLater(windowId)
        forgetParkedCell(windowId)
        forgetTerminalSessionOnWindowClose(windowId)
        if !skipClosedWindowsCache { cacheClosedWindowIfNeeded() }
        let parent = unbindFromParent().parent
        let deadWindowWorkspace = parent.nodeWorkspace
        let focus = focus
        if let deadWindowWorkspace, deadWindowWorkspace == focus.workspace ||
            deadWindowWorkspace == prevFocusedWorkspace && prevFocusedWorkspaceDate.distance(to: .now) < 1
        {
            switch parent.cases {
                case .tilingContainer, .workspace, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
                    let deadWindowFocus = deadWindowWorkspace.toLiveFocus()
                    _ = setFocus(to: deadWindowFocus)
                    // Guard against "Apple Reminders popup" bug: https://github.com/nikitabobko/AeroSpace/issues/201
                    if focus.windowOrNil?.app.pid != app.pid {
                        // Force focus to fix macOS annoyance with focused apps without windows.
                        //   https://github.com/nikitabobko/AeroSpace/issues/65
                        deadWindowFocus.windowOrNil?.nativeFocus()
                    }
                case .macosPopupWindowsContainer, .macosMinimizedWindowsContainer:
                    break // Don't switch back on popup destruction
            }
        }
    }

    @MainActor override var title: String { get async throws { try await macApp.getAxTitle(windowId) ?? "" } }
    @MainActor override var cwd: String? { get async throws { try await macApp.getAxCwd(windowId) } }
    @MainActor override var isMacosFullscreen: Bool { get async throws { try await macApp.isMacosNativeFullscreen(windowId) == true } }
    @MainActor override var isMacosMinimized: Bool { get async throws { try await macApp.isMacosNativeMinimized(windowId) == true } }

    @MainActor
    override func nativeFocus() {
        macApp.nativeFocus(windowId)
    }

    override func closeAxWindow() {
        garbageCollect(skipClosedWindowsCache: true)
        macApp.closeAndUnregisterAxWindow(windowId)
    }

    // todo it's part of the window layout and should be moved to layoutRecursive.swift
    @MainActor
    func hideInCorner(_ corner: OptimalHideCorner) async throws {
        guard let nodeMonitor else { return }
        // mur — every refresh hides every window of a hidden workspace
        // again. Already in that corner of that monitor (and nothing has
        // moved it since): no AX read, no write.
        let spot = HiddenSpot(corner: corner, monitor: nodeMonitor.visibleRect)
        if isHiddenInCorner, hiddenSpot?.isSame(as: spot) == true, !WindowAnimator.shared.animatingIds.contains(windowId) { return }
        // mur — a spring still running would pull it back on screen on its
        // next frame, and it glided across the screen as it was hidden.
        WindowAnimator.shared.cancel(windowId)
        // Don't accidentally override prevUnhiddenEmulationPosition in case of subsequent `hideInCorner` calls
        if !isHiddenInCorner {
            guard let windowRect = try await getAxRect() else { return }
            // Check for isHiddenInCorner for the second time because of the suspension point above
            if !isHiddenInCorner {
                let topLeftCorner = windowRect.topLeftCorner
                let monitorRect = windowRect.center.monitorApproximation.rect // Similar to layoutFloatingWindow. Non idempotent
                let absolutePoint = topLeftCorner - monitorRect.topLeftCorner
                prevUnhiddenProportionalPositionInsideWorkspaceRect =
                    CGPoint(x: absolutePoint.x / monitorRect.width, y: absolutePoint.y / monitorRect.height)
            }
        }
        let p: CGPoint
        switch corner {
            case .bottomLeftCorner:
                guard let s = try await getAxSize() else { fallthrough }
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : CGPoint(x: 1, y: -1)
                p = nodeMonitor.visibleRect.bottomLeftCorner + onePixelOffset + CGPoint(x: -s.width, y: 0)
            case .bottomRightCorner:
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : CGPoint(x: 1, y: 1)
                p = nodeMonitor.visibleRect.bottomRightCorner - onePixelOffset
        }
        setAxFrame(p, nil)
        hiddenSpot = spot
        // mur — its AXMoved is our own echo, not a reason for another refresh
        // (`cancel` above forgot the last write).
        WindowAnimator.shared.wroteFrame(windowId)
    }

    @MainActor
    func unhideFromCorner() {
        guard let prevUnhiddenProportionalPositionInsideWorkspaceRect else { return }
        guard let nodeWorkspace else { return } // hiding only makes sense for workspace windows
        guard let parent else { return }

        switch getChildParentRelation(child: self, parent: parent) {
            // Just a small optimization to avoid unnecessary AX calls for non floating windows
            // Tiling windows should be unhidden with layoutRecursive anyway
            case .floatingWindow:
                let workspaceRect = nodeWorkspace.workspaceMonitor.rect
                var newX = workspaceRect.topLeftX + workspaceRect.width * prevUnhiddenProportionalPositionInsideWorkspaceRect.x
                var newY = workspaceRect.topLeftY + workspaceRect.height * prevUnhiddenProportionalPositionInsideWorkspaceRect.y
                // todo we probably should replace lastFloatingSize with proper floating window sizing
                // https://github.com/nikitabobko/AeroSpace/issues/1519
                let windowWidth = lastFloatingSize?.width ?? 0
                let windowHeight = lastFloatingSize?.height ?? 0
                newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
                newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))

                setAxFrame(CGPoint(x: newX, y: newY), nil)
            case .macosNativeFullscreenWindow, .macosNativeHiddenAppWindow, .macosNativeMinimizedWindow,
                 .macosPopupWindow, .tiling, .rootTilingContainer, .shimContainerRelation: break
        }

        self.prevUnhiddenProportionalPositionInsideWorkspaceRect = nil
        hiddenSpot = nil
    }

    override var isHiddenInCorner: Bool {
        prevUnhiddenProportionalPositionInsideWorkspaceRect != nil
    }

    override func getAxSize() async throws -> CGSize? {
        try await macApp.getAxSize(windowId)
    }

    // mur — every write forgets what mur knew of the frame (`placedFrame`,
    // `hiddenSpot`); the callers that know the result set it again after.
    override func setAxFrame(_ topLeft: CGPoint?, _ size: CGSize?) {
        frameChangedElsewhere()
        macApp.setAxFrame(windowId, topLeft, size)
    }

    override func setAxFrameForAnimation(_ rect: Rect, sizeFirst: Bool, landed: @escaping @Sendable () -> Void) {
        frameChangedElsewhere()
        macApp.setAxFrameForAnimation(windowId, rect, sizeFirst: sizeFirst, landed: landed)
    }

    func setAxFrameBlocking(_ topLeft: CGPoint?, _ size: CGSize?) async throws {
        frameChangedElsewhere()
        try await macApp.setAxFrameBlocking(windowId, topLeft, size)
    }

    override func frameChangedElsewhere() {
        super.frameChangedElsewhere()
        hiddenSpot = nil
    }

    override func getAxRect() async throws -> Rect? {
        try await macApp.getAxRect(windowId)
    }
}

extension Window {
    @MainActor
    func relayoutWindow(on workspace: Workspace, forceTile: Bool = false) async throws {
        let data = forceTile
            ? unbindAndGetBindingDataForNewTilingWindow(workspace, window: self)
            : try await unbindAndGetBindingDataForNewWindow(self.asMacWindow().windowId, self.asMacWindow().macApp, workspace, window: self)
        bind(to: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewWindow(_ windowId: UInt32, _ macApp: MacApp, _ workspace: Workspace, window: Window?) async throws -> BindingData {
    bindingDataForNewWindow(try await newWindowType(windowId, macApp), workspace, window: window)
}

@MainActor
private func newWindowType(_ windowId: UInt32, _ macApp: MacApp) async throws -> AxUiElementWindowType {
    let windowLevel = getWindowLevel(for: windowId)
    let type = try await macApp.getAxUiElementWindowType(windowId, windowLevel)
    // mur — too small to be a window anyone works in (a browser's link-hover
    // bubble): it never gets a tile (`SmallWindows.swift`).
    if type != .popup, try await isTooSmallToTile(windowId, macApp) { return .popup }
    return type
}

// Unsafe like the one above: it leaves `window` unbound.
@MainActor
private func bindingDataForNewWindow(_ type: AxUiElementWindowType, _ workspace: Workspace, window: Window?) -> BindingData {
    switch type {
        case .popup: BindingData(parent: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        // mur — a dialog tiles like any window: only the user floats one.
        case .dialog, .window: unbindAndGetBindingDataForNewTilingWindow(workspace, window: window)
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewTilingWindow(_ workspace: Workspace, window: Window?) -> BindingData {
    window?.unbindFromParent() // It's important to unbind to get correct data from below
    let mruWindow = workspace.mostRecentWindowRecursive
    if let mruWindow, let tilingParent = mruWindow.parent as? TilingContainer {
        return BindingData(
            parent: tilingParent,
            adaptiveWeight: WEIGHT_AUTO,
            index: mruWindow.ownIndex.orDie() + 1,
        )
    } else {
        return BindingData(
            parent: workspace.rootTilingContainer,
            adaptiveWeight: WEIGHT_AUTO,
            index: INDEX_BIND_LAST,
        )
    }
}

@MainActor
func tryOnWindowDetected(_ window: Window) async throws {
    guard let parent = window.parent else { return }
    switch parent.cases {
        case .tilingContainer, .workspace, .macosMinimizedWindowsContainer,
             .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
            try await onWindowDetected(window)
        case .macosPopupWindowsContainer:
            break
    }
}

@MainActor
private func onWindowDetected(_ window: Window) async throws {
    broadcastEvent(.windowDetected(
        windowId: window.windowId,
        workspace: window.nodeWorkspace?.name,
        appBundleId: window.app.rawAppBundleId,
        appName: window.app.name,
    ))
    for callback in config.onWindowDetected where try await callback.matches(window) {
        _ = try await callback.run.runCmdSeq(.defaultEnv.copy(\.windowId, window.windowId), .emptyStdin)
        if !callback.checkFurtherCallbacks {
            return
        }
    }
}

extension WindowDetectedCallback {
    @MainActor
    func matches(_ window: Window) async throws -> Bool {
        if let startupMatcher = matcher.duringAeroSpaceStartup, startupMatcher != isStartup {
            return false
        }
        if let regex = matcher.windowTitleRegexSubstring, !(try await window.title).contains(caseInsensitiveRegex: regex) {
            return false
        }
        if let appId = matcher.appId, appId != window.app.rawAppBundleId {
            return false
        }
        if let regex = matcher.appNameRegexSubstring, !(window.app.name ?? "").contains(caseInsensitiveRegex: regex) {
            return false
        }
        if let workspace = matcher.workspace, workspace != window.nodeWorkspace?.name {
            return false
        }
        return true
    }
}

/// mur — a corner `hideInCorner` parked a window in: the corner and the
/// visible rect of the monitor it was computed from. The bottom-left spot
/// also depends on the window's width, which only changes by a write (that
/// forgets the spot) or a resize mur notices (`frameChangedElsewhere`).
struct HiddenSpot {
    let corner: OptimalHideCorner
    let monitor: Rect

    func isSame(as other: HiddenSpot) -> Bool {
        corner == other.corner && monitor.isClose(to: other.monitor, eps: 0.5)
    }
}
