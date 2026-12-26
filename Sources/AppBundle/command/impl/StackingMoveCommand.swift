import AppKit
import Common
import Foundation

/// `stacking-move` fallback when the focused window has no in-workspace
/// target in the requested direction (alone at a lane edge, or no
/// slot-mate at a slot edge). Direction-based, not orientation-based:
///   - up/down  → move the window to the prev/next workspace on the
///                same monitor and follow focus. Always wraps within
///                the monitor's workspace list.
///   - left/right → move the window to the active workspace of the
///                  monitor in that direction. If there's no monitor
///                  there, return false so the caller can fall back to
///                  the existing edge-shrink behaviour.
/// Returns true if the window was relocated, false if the caller should
/// run its in-workspace fallback (the shrink).
@MainActor
private func crossWorkspaceOrMonitorFallback(
    direction: CardinalDirection,
    window: Window,
    sourceWorkspace: Workspace,
    target: LiveFocus,
    io: CmdIo,
) -> Bool {
    let dest: Workspace? = switch direction {
        case .up, .down:
            getNextPrevWorkspace(
                current: sourceWorkspace,
                isNext: direction == .down,
                wrapAround: true,
                stdin: nil,
                target: target,
            )
        case .left, .right:
            switch MonitorTarget.direction(direction).resolve(
                sourceWorkspace.workspaceMonitor, wrapAround: false,
            ) {
                case .success(let monitor): monitor.activeWorkspace
                case .failure:               nil
            }
    }
    guard let dest, dest != sourceWorkspace else { return false }
    // Its own column on `dest`: the size it had when this run of moves began.
    let sourceRect = startMove(of: window, renderedAt: gridRect(of: window, in: sourceWorkspace) ?? window.lastAppliedLayoutPhysicalRect)
    _ = moveWindowToWorkspace(
        window, dest, io,
        focusFollowsWindow: true, failIfNoop: false,
        sourceRect: sourceRect,
        entry: entryPoint(into: dest, direction: direction, sourceRect: sourceRect, sourceWorkspace: sourceWorkspace),
        // Back on a workspace it has been on: where it was there, not at
        // the edge it crosses (`mountWhereItWas`).
        rememberedFirst: true,
    )
    if let newSpan = dest.stackingLayout.placements[window.windowId] {
        StackingHud.shared.update(layout: dest.stackingLayout, span: newSpan)
    }
    return true
}

/// Where a window moved in `direction` enters `dest`: on the edge opposite
/// the move (right → dest's left edge, down → dest's top edge, …), aligned
/// to where it left the source (mapped proportionally across monitors of
/// different sizes). Its column of its own (`mountInOwnColumn`) is inserted
/// there: a move right lands leftmost, a move left rightmost, and a move up
/// or down beside the column it was above or below.
@MainActor
private func entryPoint(
    into dest: Workspace,
    direction: CardinalDirection,
    sourceRect: Rect?,
    sourceWorkspace: Workspace,
) -> CGPoint {
    let destAvail = dest.workspaceMonitor.visibleRectPaddedByOuterGaps
    let srcAvail = sourceWorkspace.workspaceMonitor.visibleRectPaddedByOuterGaps
    let srcCenter = sourceRect?.center ?? srcAvail.center
    let fx = srcAvail.width > 0 ? (srcCenter.x - srcAvail.topLeftX) / srcAvail.width : 0.5
    let fy = srcAvail.height > 0 ? (srcCenter.y - srcAvail.topLeftY) / srcAvail.height : 0.5
    return switch direction {
        case .right: CGPoint(x: destAvail.topLeftX + 1,                  y: destAvail.topLeftY + fy * destAvail.height)
        case .left:  CGPoint(x: destAvail.topLeftX + destAvail.width - 1, y: destAvail.topLeftY + fy * destAvail.height)
        case .down:  CGPoint(x: destAvail.topLeftX + fx * destAvail.width, y: destAvail.topLeftY + 1)
        case .up:    CGPoint(x: destAvail.topLeftX + fx * destAvail.width, y: destAvail.topLeftY + destAvail.height - 1)
    }
}

/// `mur stacking-move <left|down|up|right>` — move the focused window in
/// the given cardinal direction by swapping with its neighbour.
///
///   - landscape: left/right swap whole columns; up/down swap two rows
///     within the focused lane.
///   - portrait: up/down swap whole rows (lane axis flipped); left/right
///     swap two columns within the focused row.
///
/// Compared to `stacking-resize` (the bloom resize), `stacking-move` is a true
/// move: it carries every other window in the swapped column/row along
/// for the ride and preserves the lane / slot weights of each side.
struct StackingMoveCommand: Command {
    let args: StackingMoveCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard config.experimentalStackingLayout else {
            io.err("stacking-move requires `experimental-stacking-layout = true` in mur.toml")
            return .fail
        }
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            io.err("stacking-move needs a focused window or --window-id <id>")
            return .fail
        }
        let workspace = target.workspace
        let layout = workspace.stackingLayout
        // Floating window → register it into the grid on first
        // keybinding press; subsequent presses run the move as usual.
        // Same affordance as `stacking-resize` so the move keybinding can
        // also be used to "tile" a floating window in one keystroke.
        if layout.placements[window.windowId] == nil {
            let focusedLane = focus.windowOrNil
                .flatMap { layout.placements[$0.windowId]?.lane0 }
            let span = layout.placementForNewWindow(focusedLane: focusedLane)
            layout.place(window.windowId, at: span)
            StackingHud.shared.update(layout: layout, span: span)
            Task { @MainActor in
                let appId = window.app.rawAppBundleId ?? ""
                let title = (try? await window.title) ?? ""
                windowMemory.remember(appId: appId, title: title, workspace: workspace.name, shape: layout.shape, span: span)
                windowMemory.save()
                persistWindowStateSoon()
                // Siblings' slots shift with a move/resize too — sweep the layout.
                persistWindowStateSoon()
            }
            return .succ
        }
        guard let current = layout.placements[window.windowId] else {
            io.err("window \(window.windowId) is not in the grid (use stacking-place to add it)")
            return .fail
        }

        // Every move, on either axis, is a move start: it makes this the
        // window whose size is remembered (`MoveSizeMemory`).
        let rememberedRect = startMove(of: window, renderedAt: gridRect(of: window, in: workspace))

        let shape = layout.shape
        let isLaneAxis: Bool
        let signum: Int
        switch (shape.orientation, args.direction.val) {
            case (.landscape, .left):  (isLaneAxis, signum) = (true,  -1)
            case (.landscape, .right): (isLaneAxis, signum) = (true,  +1)
            case (.landscape, .up):    (isLaneAxis, signum) = (false, -1)
            case (.landscape, .down):  (isLaneAxis, signum) = (false, +1)
            case (.portrait,  .up):    (isLaneAxis, signum) = (true,  -1)
            case (.portrait,  .down):  (isLaneAxis, signum) = (true,  +1)
            case (.portrait,  .left):  (isLaneAxis, signum) = (false, -1)
            case (.portrait,  .right): (isLaneAxis, signum) = (false, +1)
        }

        if isLaneAxis {
            // Deterministic lane-axis move (no alternation), keyed on how
            // many windows share the source column:
            //   - MORE THAN ONE window → EXTRACT the focused window into a
            //     brand-new column in the press direction (works at an edge
            //     too). The column-mates stay put.
            //   - exactly ONE window → MERGE it into the adjacent column as
            //     a new row, emptying the source column. With no adjacent
            //     column it spills to the next workspace / monitor.
            let myLane = signum > 0 ? current.lane1 : current.lane0
            let used = layout.usedLanes
            guard let visIdx = used.firstIndex(of: myLane) else { return .succ }
            let neighborVisIdx = signum > 0 ? visIdx + 1 : visIdx - 1
            let hasLaneMates = layout.windows(in: myLane).count >= 2

            let (lanesBefore, totalBefore) = (layout.usedLanes.count, layout.usedLaneTotal)
            if hasLaneMates {
                // >1 window in the source column → extract into a new column.
                // Alone in its new column, it gets back the width it had
                // when this run of moves began; the others shrink to make room.
                let insertIdx = signum > 0 ? myLane + 1 : myLane
                layout.insertLane(at: insertIdx)
                layout.place(window.windowId, at: TileSpan(
                    lane0: insertIdx, lane1: insertIdx, slot0: 0, slot1: 0,
                ))
                // The column it leaves gets back the width it had before
                // this window joined it halfway (`JoinedColumnMemory`).
                restoreColumnLeft(by: window)
                keepColumnWidth(of: window, in: workspace, sourceRect: rememberedRect)
                // A full strip stays full.
                layout.fillAfterMove(usedLanesBefore: lanesBefore, usedTotalBefore: totalBefore)
            } else if neighborVisIdx >= 0 && neighborVisIdx < used.count {
                // Lone window + an adjacent column → merge as a new row,
                // inserted at the slot matching the window's current
                // position (above/below the neighbour's rows). It does NOT
                // share a cell with (stack on top of) an existing window.
                let targetLane = used[neighborVisIdx]
                let available = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
                let resolved = ResolvedGaps(gaps: config.gaps, monitor: workspace.workspaceMonitor)
                let sg = CGFloat(resolved.inner.get(
                    layout.shape.orientation == .landscape ? .v : .h,
                ))
                let focusedRect = window.lastAppliedLayoutPhysicalRect
                    ?? layout.resolveRect(for: window.windowId, in: available, innerGap: sg)
                let center = focusedRect?.center ?? available.center
                let insertAt = layout.insertionSlot(
                    in: targetLane, at: center, available: available, innerGap: sg,
                )
                let joined = columnAboutToBeJoined(lane: targetLane, in: workspace, by: window)
                layout.insertSlot(in: targetLane, at: insertAt)
                layout.place(window.windowId, at: TileSpan(
                    lane0: targetLane, lane1: targetLane,
                    slot0: insertAt, slot1: insertAt,
                ))
                // Its row: halfway between its old height and an equal share.
                keepRowHeight(of: window, in: workspace, sourceRect: focusedRect)
                // The column meets it halfway, until it moves on.
                restoreColumnLeft(by: window)
                meetHalfway(window, joined: joined, in: workspace, windowRect: rememberedRect)
                // Its old column is gone: the others fill its room.
                layout.fillAfterMove(usedLanesBefore: lanesBefore, usedTotalBefore: totalBefore)
            } else {
                // Lone window at the edge, no adjacent column → spill to the
                // next workspace (up/down) / monitor (left/right). If there's
                // no monitor in that direction, do nothing — no edge resize.
                _ = crossWorkspaceOrMonitorFallback(
                    direction: args.direction.val,
                    window: window,
                    sourceWorkspace: workspace,
                    target: target,
                    io: io,
                )
            }
        } else {
            // Slot axis (top/bottom in landscape, left/right in portrait):
            //   - slot-mates exist (focused shares the cell) → EXTRACT
            //     focused into a fresh slot so they un-overlap.
            //   - neighbour slot exists → SWAP the two rows.
            //   - edge, no slot-mates → next/prev workspace, else shrink.
            //
            // A swap, not "place at the neighbour's slot": `place` INSERTS
            // (it pushes the occupant down a slot), so placing at slot+1
            // put the neighbour at slot+2 and compaction then slid both
            // back up — moving DOWN was a no-op while moving up worked.
            let myLane = current.lane0
            let mySlot = signum > 0 ? current.slot1 : current.slot0
            let slots = layout.slotCount(in: myLane)
            let neighborSlot = signum > 0 ? mySlot + 1 : mySlot - 1
            let slotMates = layout.placements.contains { wid, span in
                wid != window.windowId
                    && span.lane0 <= myLane && myLane <= span.lane1
                    && span.slot0 <= mySlot && mySlot <= span.slot1
            }
            if slotMates {
                let insertAt = signum > 0 ? mySlot + 1 : mySlot
                layout.insertSlot(in: myLane, at: insertAt)
                layout.place(window.windowId, at: TileSpan(
                    lane0: myLane, lane1: myLane,
                    slot0: insertAt, slot1: insertAt,
                ))
            } else if neighborSlot >= 0 && neighborSlot < slots {
                layout.swapSlots(in: myLane, mySlot, neighborSlot)
            } else {
                // Edge of lane, no slot-mate, no neighbour slot → no
                // in-workspace target. up/down → next/prev workspace;
                // left/right → next monitor in that direction; otherwise
                // fall back to shrink.
                if !crossWorkspaceOrMonitorFallback(
                    direction: args.direction.val,
                    window: window,
                    sourceWorkspace: workspace,
                    target: target,
                    io: io,
                ) {
                    StackingResize.resizeSlot(layout: layout, lane: myLane, slot: mySlot, signum: -1)
                }
            }
        }

        // Re-fetch the focused window's new placement for HUD + memory.
        if let newSpan = layout.placements[window.windowId] {
            StackingHud.shared.update(layout: layout, span: newSpan)
            Task { @MainActor in
                let appId = window.app.rawAppBundleId ?? ""
                let title = (try? await window.title) ?? ""
                windowMemory.remember(appId: appId, title: title, workspace: workspace.name, shape: shape, span: newSpan)
                windowMemory.save()
                persistWindowStateSoon()
                // Siblings' slots shift with a move/resize too — sweep the layout.
                persistWindowStateSoon()
            }
        }
        return .succ
    }
}
