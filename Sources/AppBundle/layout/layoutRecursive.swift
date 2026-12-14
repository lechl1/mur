import AppKit
import Common

extension Workspace {
    @MainActor
    func layoutWorkspace() async throws {
        // mur — phase 1.3. When the experimental grid is enabled AND it
        // owns at least one window, dispatch to the grid path. Otherwise
        // fall through to the existing tree-based layout. This means the
        // tree continues to drive layout for any pre-existing windows
        // that haven't been migrated into the grid yet.
        if config.experimentalStackingLayout && !stackingLayout.isEmpty {
            try await layoutWorkspaceWithStacking()
            return
        }
        if isEffectivelyEmpty { return }
        let rect = workspaceMonitor.visibleRectPaddedByOuterGaps
        // If monitors are aligned vertically and the monitor below has smaller width, then macOS may not allow the
        // window on the upper monitor to take full width. rect.height - 1 resolves this problem
        // But I also faced this problem in monitors horizontal configuration. ¯\_(ツ)_/¯
        try await layoutRecursive(rect.topLeftCorner, width: rect.width, height: rect.height - 1, virtual: rect, LayoutContext(self))
    }

    /// mur — drop cells whose window can no longer render in them, so no
    /// column is left standing empty.
    ///
    /// A cell survives only while its window still exists, still belongs to
    /// THIS workspace, and is in standard layout (not parked in one of the
    /// macOS-native shim containers: minimized / fullscreen / hidden app).
    /// Anything else reserves a lane that draws as an empty column — a
    /// window that died while its workspace was hidden, one moved away by a
    /// path that didn't clean up, or one whose native state changed between
    /// refreshes. `remove()` runs `compactGaps()`, so the survivors close
    /// ranks and the strip re-centres.
    @MainActor
    private func pruneStackingLayout() {
        for windowId in Array(stackingLayout.placements.keys) {
            guard let window = Window.get(byId: windowId) else {
                _ = stackingLayout.remove(windowId)
                continue
            }
            if window.nodeWorkspace !== self {
                _ = stackingLayout.remove(windowId)
            } else if explicitlyFloatingWindowIds.contains(windowId) {
                // A float the user asked for (`on-window-detected`, `layout
                // floating`) wins over every path that put it in a cell:
                // the restore re-placed a window its rule had just floated.
                _ = stackingLayout.remove(windowId)
                if !window.isFloating { window.bindAsFloatingWindow(to: self) }
            } else if window.layoutReason != .standard {
                stackingLayout.park(windowId)
            }
        }
    }

    /// mur — phase 1.3 stacking-based layout dispatch.
    ///
    /// Walks `stackingLayout.zOrder` back→front and `setAxFrame`s each tiled
    /// window to the rect resolved from its `TileSpan`. Floating windows
    /// (direct Window children of this Workspace) are then laid out by
    /// the existing path. The tree (`rootTilingContainer`) is dormant
    /// when this method runs.
    ///
    /// Z-order: setAxFrame doesn't control front-to-back ordering on its
    /// own; that's a focus/raise concern handled when a window is
    /// promoted in `stackingLayout`. This function only places geometry.
    @MainActor
    private func layoutWorkspaceWithStacking() async throws {
        let context = LayoutContext(self)
        pruneStackingLayout()
        // In the grid ⇒ tiled in the tree, whatever path put it there. Every
        // deliberate float removes the window from the grid first.
        for windowId in stackingLayout.zOrder {
            if let window = Window.get(byId: windowId) { tileInTreeIfInGrid(window, in: self) }
        }
        stackingLayout.minimumWindowWidth = CGFloat(max(0, config.minimumWindowWidth))
        let rect = workspaceMonitor.visibleRectPaddedByOuterGaps
        // Reshape if monitor orientation has changed since last layout.
        let mon = rect
        let nowOrientation = LayoutOrientation.forMonitor(width: mon.width, height: mon.height)
        if nowOrientation != stackingLayout.shape.orientation {
            _ = stackingLayout.reshape(to: LayoutShape(orientation: nowOrientation, lanes: stackingLayout.shape.lanes))
        }
        // Single-axis inner gap for now (slot axis). Lane-axis gap is
        // a refinement for a later commit; in the meantime, slots and
        // lanes share the same gap for visual consistency.
        let slotGap = CGFloat(context.resolvedGaps.inner.get(
            stackingLayout.shape.orientation == .landscape ? .v : .h,
        ))
        // mur — a window whose minimum can't fit moves, or floats
        // (`OverflowingWindows.swift`).
        fixOverflowingMinimums(in: rect, innerGap: slotGap)
        // mur — a shape the user has sized before gets those sizes back
        // (`PreferredSizes.swift`).
        preferredSizeStore.layoutWillResolve(
            stackingLayout, workspace: name,
            allowed: !isRestoringWindowState && currentlyResizedWithMouseWindowId == nil,
        )

        // mur — a column is never grown to fill the screen (fit-or-center),
        // but it IS widened to a window's minimum size, once the fill check
        // below has learned it (`StackingLayout.minimumSizes`); the other
        // columns give way. The stored lane weights are left alone, so the
        // user's chosen widths come back once that window is gone.

        // mur — collect every window's target rect FIRST, then hand the whole
        // set to the animator after the loop. Computing all targets up front
        // means columns that swap positions animate past each other (each
        // window's current position is captured before any window moves).
        var animationBatch: [(window: Window, from: Rect?, to: Rect)] = []
        for windowId in stackingLayout.zOrder {
            guard let window = Window.get(byId: windowId) else { continue }
            if window.windowId == currentlyManipulatedWithMouseWindowId { continue }
            guard let cell = stackingLayout.resolveRect(for: windowId, in: rect, innerGap: slotGap) else { continue }
            let r = aspectFit(cell, lock: aspectLocks[windowId], minimumWidth: stackingLayout.minimumSizes[windowId]?.width ?? 0)
            let previous = window.lastAppliedLayoutPhysicalRect
            window.lastAppliedLayoutVirtualRect = r
            window.lastAppliedLayoutPhysicalRect = r
            animationBatch.append((window: window, from: previous, to: r))
        }
        // mur — animate the whole set together (single shared clock → all
        // windows/columns in the move start and finish in lockstep).
        WindowAnimator.shared.animateBatch(animationBatch)
        // mur — post-layout FILL PASS, once the animation has settled.
        for item in animationBatch {
            scheduleFillCheck(window: item.window, target: item.to, in: self)
        }
        for window in children.filterIsInstance(of: Window.self) {
            window.lastAppliedLayoutPhysicalRect = nil
            window.lastAppliedLayoutVirtualRect = nil
            try await window.layoutFloatingWindow(context)
        }
    }
}

extension TreeNode {
    @MainActor
    fileprivate func layoutRecursive(_ point: CGPoint, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        let physicalRect = Rect(topLeftX: point.x, topLeftY: point.y, width: width, height: height)
        switch nodeCases {
            case .workspace(let workspace):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                try await workspace.rootTilingContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
                for window in workspace.children.filterIsInstance(of: Window.self) {
                    window.lastAppliedLayoutPhysicalRect = nil
                    window.lastAppliedLayoutVirtualRect = nil
                    try await window.layoutFloatingWindow(context)
                }
            case .window(let window):
                if window.windowId != currentlyManipulatedWithMouseWindowId {
                    lastAppliedLayoutVirtualRect = virtual
                    if window.isFullscreen && window == context.workspace.rootTilingContainer.mostRecentWindowRecursive {
                        lastAppliedLayoutPhysicalRect = nil
                        window.layoutFullscreen(context)
                    } else {
                        lastAppliedLayoutPhysicalRect = physicalRect
                        window.isFullscreen = false
                        window.setAxFrame(point, CGSize(width: width, height: height))
                    }
                }
            case .tilingContainer(let container):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                switch container.layout {
                    case .tiles:
                        try await container.layoutTiles(point, width: width, height: height, virtual: virtual, context)
                    case .accordion:
                        try await container.layoutAccordion(point, width: width, height: height, virtual: virtual, context)
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer:
                return // Nothing to do for weirdos
        }
    }
}

private struct LayoutContext {
    let workspace: Workspace
    let resolvedGaps: ResolvedGaps

    @MainActor
    init(_ workspace: Workspace) {
        self.workspace = workspace
        self.resolvedGaps = ResolvedGaps(gaps: config.gaps, monitor: workspace.workspaceMonitor)
    }
}

extension Window {
    @MainActor
    fileprivate func layoutFloatingWindow(_ context: LayoutContext) async throws {
        let workspace = context.workspace
        let windowRect = try await getAxRect() // Probably not idempotent
        if layoutPassIsStale() { return } // a newer pass placed it
        let currentMonitor = windowRect?.center.monitorApproximation
        if let currentMonitor, let windowRect, workspace != currentMonitor.activeWorkspace {
            let windowTopLeftCorner = windowRect.topLeftCorner
            let xProportion = (windowTopLeftCorner.x - currentMonitor.visibleRect.topLeftX) / currentMonitor.visibleRect.width
            let yProportion = (windowTopLeftCorner.y - currentMonitor.visibleRect.topLeftY) / currentMonitor.visibleRect.height

            let workspaceRect = workspace.workspaceMonitor.visibleRect
            var newX = workspaceRect.topLeftX + xProportion * workspaceRect.width
            var newY = workspaceRect.topLeftY + yProportion * workspaceRect.height

            let windowWidth = windowRect.width
            let windowHeight = windowRect.height
            newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
            newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))

            setAxFrame(CGPoint(x: newX, y: newY), nil)
        }
        if isFullscreen {
            layoutFullscreen(context)
            isFullscreen = false
        }
    }

    @MainActor
    fileprivate func layoutFullscreen(_ context: LayoutContext) {
        let monitorRect = noOuterGapsInFullscreen
            ? context.workspace.workspaceMonitor.visibleRect
            : context.workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
        setAxFrame(monitorRect.topLeftCorner, CGSize(width: monitorRect.width, height: monitorRect.height))
    }
}

extension TilingContainer {
    @MainActor
    fileprivate func layoutTiles(_ point: CGPoint, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        var point = point
        var virtualPoint = virtual.topLeftCorner

        guard let delta = ((orientation == .h ? width : height) - CGFloat(children.sumOfDouble { $0.getWeight(orientation) }))
            .div(children.count) else { return }

        let lastIndex = children.indices.last
        for (i, child) in children.enumerated() {
            child.setWeight(orientation, child.getWeight(orientation) + delta)
            let rawGap = context.resolvedGaps.inner.get(orientation).toDouble()
            // Gaps. Consider 4 cases:
            // 1. Multiple children. Layout first child
            // 2. Multiple children. Layout last child
            // 3. Multiple children. Layout child in the middle
            // 4. Single child   let rawGap = gaps.inner.get(orientation).toDouble()
            let gap = rawGap - (i == 0 ? rawGap / 2 : 0) - (i == lastIndex ? rawGap / 2 : 0)
            try await child.layoutRecursive(
                i == 0 ? point : point.addingOffset(orientation, rawGap / 2),
                width: orientation == .h ? child.hWeight - gap : width,
                height: orientation == .v ? child.vWeight - gap : height,
                virtual: Rect(
                    topLeftX: virtualPoint.x,
                    topLeftY: virtualPoint.y,
                    width: orientation == .h ? child.hWeight : width,
                    height: orientation == .v ? child.vWeight : height,
                ),
                context,
            )
            virtualPoint = orientation == .h ? virtualPoint.addingXOffset(child.hWeight) : virtualPoint.addingYOffset(child.vWeight)
            point = orientation == .h ? point.addingXOffset(child.hWeight) : point.addingYOffset(child.vWeight)
        }
    }

    @MainActor
    fileprivate func layoutAccordion(_ point: CGPoint, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        guard let mruIndex: Int = mostRecentChild?.ownIndex else { return }
        for (index, child) in children.enumerated() {
            let padding = CGFloat(config.accordionPadding)
            let (lPadding, rPadding): (CGFloat, CGFloat) = switch index {
                case 0 where children.count == 1: (0, 0)
                case 0:                           (0, padding)
                case children.indices.last:       (padding, 0)
                case mruIndex - 1:                (0, 2 * padding)
                case mruIndex + 1:                (2 * padding, 0)
                default:                          (padding, padding)
            }
            switch orientation {
                case .h:
                    try await child.layoutRecursive(
                        point + CGPoint(x: lPadding, y: 0),
                        width: width - rPadding - lPadding,
                        height: height,
                        virtual: virtual,
                        context,
                    )
                case .v:
                    try await child.layoutRecursive(
                        point + CGPoint(x: 0, y: lPadding),
                        width: width,
                        height: height - lPadding - rPadding,
                        virtual: virtual,
                        context,
                    )
            }
        }
    }
}

// MARK: - Post-layout fill pass

/// mur — a window doesn't always end up the size mur asked for. An app with
/// a minimum width clamps a narrow column and keeps the size it had (that
/// minimum is learned here and honoured by the layout); others
/// simply drop a resize that arrives while they're busy launching. Either
/// way the window stops filling its column and leaves a gap beside it, which
/// also throws off how centred the strip looks.
///
/// So: after the layout animation settles, compare the window's ACTUAL rect
/// against the cell it was given and re-issue the frame if it doesn't fill
/// it. Bounded by `fillRetryLimit` attempts per target so an app that
/// physically cannot take the size isn't poked forever.
@MainActor private var fillAttempts: [WindowId: (target: Rect, count: Int)] = [:]
/// The window is gone (`MacWindow.garbageCollect`). A check only dropped
/// its entry when the window had gone by the time it ran.
@MainActor
func forgetFillAttempts(_ windowId: WindowId) {
    fillAttempts.removeValue(forKey: windowId)
}

private let fillRetryLimit = 2
private let fillTolerance: CGFloat = 2
/// A learned minimum at or above this fraction of the screen isn't a
/// minimum — the window is ignoring resizes. See `scheduleFillCheck`.
private let maxLearnedMinimumFraction: CGFloat = 0.9
/// Up to this much short of its row is a window snapping to its own size
/// increments, not one that can't be taller. See `scheduleFillCheck`.
private let maxSnapShortfall: CGFloat = 32

@MainActor
private func scheduleFillCheck(window: Window, target: Rect, in workspace: Workspace) {
    let windowId = window.windowId
    let previous = fillAttempts[windowId]
    let sameTarget = previous.map {
        abs($0.target.width - target.width) <= fillTolerance
            && abs($0.target.height - target.height) <= fillTolerance
            && abs($0.target.topLeftX - target.topLeftX) <= fillTolerance
            && abs($0.target.topLeftY - target.topLeftY) <= fillTolerance
    } ?? false
    if sameTarget {
        if (previous?.count ?? 0) >= fillRetryLimit { return }
    } else {
        fillAttempts[windowId] = (target, 0)
    }
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard let window = Window.get(byId: windowId) else {
            fillAttempts.removeValue(forKey: windowId)
            return
        }
        // Mid-flight or under the mouse: not our rect to judge.
        if WindowAnimator.shared.isDrivingFrame(windowId) { return }
        if windowId == currentlyManipulatedWithMouseWindowId || currentlyResizedWithMouseWindowId != nil { return }
        // A later layout gave it another rect: this target is stale, and
        // writing it would shrink (or grow) the window back for a moment
        // until the next layout. That was the flicker of a resize by keys
        // or mouse: every step queued a check of the step before.
        guard window.lastAppliedLayoutPhysicalRect.map({ $0.isClose(to: target, eps: 0.5) }) == true else { return }
        guard let actual = try? await window.getAxRect(), actual.isPlausibleWindowSize else { return }
        // mur — not where mur put it, though no notification said so (one
        // that came within `echoSpan` of our write passed for our echo): the
        // next layout writes it again instead of skipping it as placed. A
        // size off by a few points is a window snapping to its increments,
        // and the checks below handle a size.
        if abs(actual.topLeftX - target.topLeftX) > fillTolerance || abs(actual.topLeftY - target.topLeftY) > fillTolerance {
            window.frameChangedElsewhere()
        }
        let fills = abs(actual.width - target.width) <= fillTolerance
            && abs(actual.height - target.height) <= fillTolerance
        if fills {
            fillAttempts[windowId] = (target, fillRetryLimit) // settled; stop retrying
            return
        }
        fillAttempts[windowId] = (target, (fillAttempts[windowId]?.count ?? 0) + 1)
        window.setAxFrame(target.topLeftCorner, target.size)
        // mur — still BIGGER than its cell after being told again: the app
        // may have a minimum size (Spotify won't go below ~800px wide).
        // Asking forever changes nothing, so record the minimum and lay out
        // again — `laneExtents` widens the column to fit and the others give
        // way. But a WRONG minimum is never forgotten and pins the column
        // wide for good (Spotify learned "2056px" and covered the screen), so
        // only learn one that is unambiguous:
        //  - on a visible workspace (a hidden one's windows are parked in a
        //    corner, not at the rect being judged);
        //  - the same oversized size on every check for ~1.5s, so a slow
        //    app still catching up (or one dropping a resize while
        //    launching) isn't mistaken for a constrained one;
        //  - less than `maxLearnedMinimumFraction` of the screen: a window
        //    that stays full-screen-sized is ignoring mur, not small-limited.
        //
        // mur — and SHORTER than its row (narrower in portrait), beside other
        // rows: it can't be that tall, and the gap it leaves is the column
        // not being filled. Same stability rule; then its size is recorded
        // as a maximum and the rows around it take up the rest
        // (`slotExtents`). Short by a few points is a window snapping to
        // its own increments (a terminal's character rows), not a maximum.
        let landscape = workspace.stackingLayout.shape.orientation == .landscape
        let short = landscape
            ? actual.height < target.height - maxSnapShortfall
            : actual.width < target.width - maxSnapShortfall
        let big = actual.width > target.width + fillTolerance || actual.height > target.height + fillTolerance
        guard big || short else { return }
        var observed = actual.size
        for _ in 0 ..< 3 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if WindowAnimator.shared.isDrivingFrame(windowId) || windowId == currentlyManipulatedWithMouseWindowId { return }
            guard let window = Window.get(byId: windowId), let workspace = window.nodeWorkspace, workspace.isVisible,
                  workspace.stackingLayout.placements[windowId] != nil,
                  // Still the cell being judged — a relayout since moved on.
                  window.lastAppliedLayoutPhysicalRect.map({ $0.topLeftCorner == target.topLeftCorner && $0.size == target.size }) == true,
                  let again = try? await window.getAxRect(),
                  abs(again.width - observed.width) <= fillTolerance,
                  abs(again.height - observed.height) <= fillTolerance else { return }
            observed = again.size
            window.setAxFrame(target.topLeftCorner, target.size)
        }
        guard let window = Window.get(byId: windowId), let workspace = window.nodeWorkspace else { return }
        if !big {
            let layout = workspace.stackingLayout
            guard let span = layout.placements[windowId], span.lane0 == span.lane1, span.slot0 == span.slot1,
                  layout.slotCount(in: span.lane0) > 1 else { return }
            layout.lowerMaximumSize(windowId, to: landscape
                ? CGSize(width: CGFloat.infinity, height: observed.height)
                : CGSize(width: observed.width, height: .infinity))
            eprint("mur: window \(windowId) stays \(Int(landscape ? observed.height : observed.width))pt "
                + "\(landscape ? "tall" : "wide"); the rest of its column takes up the room")
            try? await layoutWorkspaces()
            return
        }
        // mur — taller than its cell: maybe an aspect-locked window (VLC)
        // sizing its height from its width, over the window below or past
        // the bottom of the screen (where macOS then shoves it onto another
        // monitor). Fitted to the cell's height from now on. Only a window
        // whose height doesn't follow its width has a minimum height.
        if observed.height > target.height + fillTolerance,
           await learnAspectLock(window, target: target, tall: Rect(topLeftX: 0, topLeftY: 0, width: observed.width, height: observed.height), tolerance: fillTolerance)
        {
            try? await layoutWorkspaces()
            return
        }
        let screen = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
        let minWidth = observed.width > target.width + fillTolerance
            && observed.width < screen.width * maxLearnedMinimumFraction ? observed.width : 0
        let minHeight = observed.height > target.height + fillTolerance
            && observed.height < screen.height * maxLearnedMinimumFraction ? observed.height : 0
        guard minWidth > 0 || minHeight > 0 else { return }
        workspace.stackingLayout.raiseMinimumSize(windowId, to: CGSize(width: minWidth, height: minHeight))
        eprint("mur: window \(windowId) has a minimum size of \(Int(minWidth))x\(Int(minHeight))")
        try? await layoutWorkspaces()
    }
}
