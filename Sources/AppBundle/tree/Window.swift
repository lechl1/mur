import AppKit
import Common

open class Window: TreeNode, Hashable {
    let windowId: UInt32
    let app: any AbstractApp
    var lastFloatingSize: CGSize?
    var isFullscreen: Bool = false
    var noOuterGapsInFullscreen: Bool = false
    var layoutReason: LayoutReason = .standard
    /// mur — the frame mur last wrote to this window in full
    /// (`WindowAnimator.place`) while nothing has moved or resized it since:
    /// any other write of mur's (`setAxFrame`, an animation frame) and any
    /// move or resize that isn't the echo of one (`frameChangedElsewhere`)
    /// clears it. A layout pass whose target is this frame writes nothing.
    var placedFrame: Rect?
    /// Where the window was on its monitor before `hideInCorner` parked it,
    /// as a fraction of the monitor; nil while it isn't hidden.
    private var prevUnhiddenProportionalPositionInsideWorkspaceRect: CGPoint?
    /// mur — where `hideInCorner` last put the window, while nothing has
    /// moved or resized it since. Hiding it there again writes nothing.
    private var hiddenSpot: HiddenSpot?

    @MainActor
    init(id: UInt32, _ app: any AbstractApp, lastFloatingSize: CGSize?, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat, index: Int) {
        self.windowId = id
        self.app = app
        self.lastFloatingSize = lastFloatingSize
        super.init(parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static func get(byId windowId: UInt32) -> Window? { // todo make non optional
        isUnitTest
            ? Workspace.all.flatMap { $0.allLeafWindowsRecursive }.first(where: { $0.windowId == windowId })
            : MacWindow.allWindowsMap[windowId]
    }

    @MainActor
    func closeAxWindow() { die("Not implemented") }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(windowId)
    }

    func getAxSize() async throws -> CGSize? { die("Not implemented") }
    var title: String { get async throws { die("Not implemented") } }
    /// Current working directory (from the window's represented document
    /// URL). Non-nil for terminals with shell integration. See `getAxCwd`.
    var cwd: String? { get async throws { nil } }
    var isMacosFullscreen: Bool { get async throws { false } }
    var isMacosMinimized: Bool { get async throws { false } } // todo replace with enum MacOsWindowNativeState { normal, fullscreen, invisible }
    var isHiddenInCorner: Bool { prevUnhiddenProportionalPositionInsideWorkspaceRect != nil }
    /// mur — where it was on its monitor before it was hidden, as a fraction.
    var hiddenProportionalSpot: CGPoint? { prevUnhiddenProportionalPositionInsideWorkspaceRect }
    @MainActor
    func nativeFocus() { die("Not implemented") }
    func getAxRect() async throws -> Rect? { die("Not implemented") }
    func getCenter() async throws -> CGPoint? { try await getAxRect()?.center }

    func setAxFrame(_ topLeft: CGPoint?, _ size: CGSize?) { die("Not implemented") }
    /// mur — the window moved or resized and mur didn't do it (the app, the
    /// user, macOS): whatever mur knows of its frame is stale.
    func frameChangedElsewhere() {
        placedFrame = nil
        hiddenSpot = nil
    }
    /// mur — one in-between frame of an animation (`WindowAnimator`): a
    /// single size and position write, size first or not. The full
    /// `setAxFrame` writes the size twice, which an app redoes its layout for
    /// on every frame. `landed` runs once the frame is written.
    func setAxFrameForAnimation(_ rect: Rect, sizeFirst _: Bool, landed: @escaping @Sendable () -> Void) {
        setAxFrame(rect.topLeftCorner, rect.size)
        landed()
    }
}

enum LayoutReason: Equatable {
    case standard
    /// Reason for the cur temp layout is macOS native fullscreen, minimize, or hide
    case macos(prevParentKind: NonLeafTreeNodeKind)
}

extension Window {
    var isFloating: Bool { parent is Workspace } // todo drop. It will be a source of bugs when sticky is introduced

    @discardableResult
    @MainActor
    func bindAsFloatingWindow(to workspace: Workspace) -> BindingData? {
        bind(to: workspace, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
    }

    func asMacWindow() -> MacWindow { self as! MacWindow }
}

extension Window {
    // todo it's part of the window layout and should be moved to layoutRecursive.swift
    /// mur — on `Window`, not `MacWindow`, so the tests' windows hide the
    /// same way (`StaleLayoutPassTest`).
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
            // mur — a layout pass newer than this one (the user switched to
            // this workspace while the app answered) has laid the window out.
            if layoutPassIsStale() { return }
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
                if layoutPassIsStale() { return }
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = app.rawAppBundleId == KnownBundleId.zoom.rawValue ? .zero : CGPoint(x: 1, y: -1)
                p = nodeMonitor.visibleRect.bottomLeftCorner + onePixelOffset + CGPoint(x: -s.width, y: 0)
            case .bottomRightCorner:
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = app.rawAppBundleId == KnownBundleId.zoom.rawValue ? .zero : CGPoint(x: 1, y: 1)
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
}
