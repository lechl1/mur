import AppKit
import Common
import Foundation

/// `mur stacking-resize <left|down|up|right>` — resize the focused
/// window's column / row **towards the centre**. The window itself stays
/// put; only lane / slot weights change. Window movement lives on
/// `mur stacking-move`.
///
///   - landscape: left/right shrink/grow the column WIDTH; up/down
///     shrink/grow the row height within the focused lane.
///   - portrait flips the axes.
///
/// Positional: the arrow pointing towards the centre of the grid grows,
/// the opposite shrinks. On the COLUMN (lane) axis the other columns give
/// or take the difference in proportion (`resizeLaneWidth`), so the strip
/// fills the screen. The ROW (slot) axis, which fills the column, moves by
/// the same step, redistributing among the other rows. The step is the
/// config's `resize-step` (`StackingResize.keyStep`).
struct StackingResizeCommand: Command {
    let args: StackingResizeCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard config.experimentalStackingLayout else {
            io.err("stacking-resize requires `experimental-stacking-layout = true` in mur.toml")
            return .fail
        }
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            io.err("stacking-resize needs a focused window or --window-id <id>")
            return .fail
        }
        let workspace = target.workspace
        let layout = workspace.stackingLayout
        // Floating window → register it into the grid on first keybinding
        // press. Subsequent presses then run the resize/move as usual.
        // This lets users "tile" a window with cmd-alt-arrow without
        // first invoking stacking-place explicitly.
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
        // The user picks new sizes: a later move keeps these (`MoveSizeMemory`).
        moveSizeMemory.forget()
        joinedColumnMemory.forget()

        let shape = layout.shape
        let isLaneAxis: Bool
        let rawSignum: Int
        switch (shape.orientation, args.direction.val) {
            case (.landscape, .left):  (isLaneAxis, rawSignum) = (true,  -1)
            case (.landscape, .right): (isLaneAxis, rawSignum) = (true,  +1)
            case (.landscape, .up):    (isLaneAxis, rawSignum) = (false, -1)
            case (.landscape, .down):  (isLaneAxis, rawSignum) = (false, +1)
            case (.portrait,  .up):    (isLaneAxis, rawSignum) = (true,  -1)
            case (.portrait,  .down):  (isLaneAxis, rawSignum) = (true,  +1)
            case (.portrait,  .left):  (isLaneAxis, rawSignum) = (false, -1)
            case (.portrait,  .right): (isLaneAxis, rawSignum) = (false, +1)
        }

        // Positional resize: the arrow key pointing towards the centre
        // of the grid grows the focused lane / slot, the opposite key
        // shrinks it. For a tile on the centre line, fall back to the
        // user-readable default — `right`/`up` grow, `left`/`down`
        // shrink (so a horizontal axis defaults to +1 grow direction
        // and a vertical axis to −1).
        let isLandscape = shape.orientation == .landscape
        let laneDefaultGrow = isLandscape ? +1 : -1   // lane axis is horizontal in landscape
        let slotDefaultGrow = isLandscape ? -1 : +1   // slot axis is vertical in landscape
        let used = layout.usedLanes
        let visIdx = used.firstIndex(of: current.lane0).map { Double($0) } ?? 0
        let laneCenter = Double(max(0, used.count - 1)) / 2.0
        let laneGrowSign: Int =
            visIdx < laneCenter ? +1 :
            visIdx > laneCenter ? -1 :
            laneDefaultGrow
        let slots = layout.slotCount(in: current.lane0)
        let slotCenter = Double(max(0, slots - 1)) / 2.0
        let slotPos = Double(current.slot0)
        let slotGrowSign: Int =
            slotPos < slotCenter ? +1 :
            slotPos > slotCenter ? -1 :
            slotDefaultGrow
        let growSignThisAxis = isLaneAxis ? laneGrowSign : slotGrowSign
        let signum = rawSignum == growSignThisAxis ? +1 : -1

        if isLaneAxis {
            // The other columns give or take the difference (matches the mouse resize).
            let press = {
                StackingResize.resizeLaneWidth(
                    layout: layout,
                    lane: current.lane0,
                    signum: signum,
                    step: StackingResize.keyStep(config.resizeStep),
                    axis: laneAxis(of: workspace),
                    divisions: StackingResize.keyGridDivisions,
                )
            }
            let weightsBefore = (0 ..< shape.lanes).map { layout.laneWeight(lane: $0) }
            let sharesBefore = layout.laneResizeShares
            let held = press()
            // A learned minimum held a column back: ask its windows again,
            // and if one takes less, make the press again from where it began.
            if !held.isEmpty {
                let weightsAfter = (0 ..< shape.lanes).map { layout.laneWeight(lane: $0) }
                fireAndForget { @MainActor in
                    guard await probeLearnedMinimums(held, layout: layout) else { return }
                    // Another press or layout since: its widths stand.
                    guard (0 ..< shape.lanes).map({ layout.laneWeight(lane: $0) }) == weightsAfter else { return }
                    layout.setLaneWeights(weightsBefore)
                    layout.laneResizeShares = sharesBefore
                    press()
                    preferredSizeStore.learn(layout)
                    try await layoutWorkspaces()
                }
            }
        } else {
            StackingResize.resizeSlot(
                layout: layout,
                lane: current.lane0,
                slot: current.slot0,
                signum: signum,
                step: StackingResize.keyStep(config.resizeStep),
                divisions: StackingResize.keyGridDivisions,
            )
        }
        // These are the sizes the user wants for this shape.
        preferredSizeStore.learn(layout)
        // Window doesn't move; HUD reflects the new lane / slot weights
        // (it queries `layout.laneWeight` / `slotWeight` on update).
        StackingHud.shared.update(layout: layout, span: current)
        Task { @MainActor in
            let appId = window.app.rawAppBundleId ?? ""
            let title = (try? await window.title) ?? ""
            windowMemory.remember(appId: appId, title: title, workspace: workspace.name, shape: shape, span: current)
            windowMemory.save()
            // Siblings' slots shift with a move/resize too — sweep the layout.
            persistWindowStateSoon()
        }
        return .succ
    }
}

/// Keyboard-driven resize helpers for `stacking-resize`. Sit alongside the
/// mouse-driven helpers already on `StackingResize`; factored out for unit
/// testing.
extension StackingResize {
    /// One key press's step, a fraction of the axis, from the config's
    /// `resize-step` percent: clamped to 1…50 so a bad value still resizes.
    static func keyStep(_ percent: Int) -> CGFloat {
        CGFloat(min(50, max(1, percent))) / 100
    }

    /// How many parts the key-resize grid divides the room windows get on
    /// each axis into, from the config: nil when `resize-snap-to-grid` is
    /// off or `resize-grid-divisions` isn't positive.
    @MainActor static var keyGridDivisions: Int? {
        config.resizeSnapToGrid && config.resizeGridDivisions > 0 ? config.resizeGridDivisions : nil
    }

    /// The splits a key resize always stops at: k/n for every n up to 7,
    /// so n equal columns or rows (1/2 … 1/7) and their complements are
    /// reachable. Exact, on the grid or not: 210 parts hold all but the
    /// quarters.
    static let keyResizeFractions: [CGFloat] = {
        var fractions: Set<Double> = []
        for n in 2 ... 7 { for k in 1 ..< n { fractions.insert(Double(k) / Double(n)) } }
        return fractions.sorted().map { CGFloat($0) }
    }()

    /// The stops of a key resize on a grid of `divisions` parts of the room
    /// the windows share (gaps left out): every multiple of `step`, on its
    /// closest line, and `keyResizeFractions`. A grid stop within half a
    /// line of a fraction gives way to the fraction.
    static func keyResizeStops(step: CGFloat, divisions: Int) -> [CGFloat] {
        let cell = 1 / CGFloat(divisions)
        var stops = keyResizeFractions
        var k: CGFloat = 1
        while k * step < 1 - 1e-9 {
            let line = (k * step / cell).rounded() * cell
            if line > 0, line < 1, !stops.contains(where: { abs($0 - line) < cell / 2 }) { stops.append(line) }
            k += 1
        }
        return stops.sorted()
    }

    /// Where one key press takes a size `current`, a fraction of the room
    /// the windows share on that axis: the next stop in the press's
    /// direction (`keyResizeStops`), so the stops are the same whichever way
    /// they're reached. Past the last stop, the plain step (the callers
    /// clamp it). No grid gives the plain step.
    static func gridStep(from current: CGFloat, signum: Int, step: CGFloat, divisions: Int?) -> CGFloat {
        let plain = current + CGFloat(signum) * step
        guard let divisions, divisions > 0, signum != 0, step > 0 else { return plain }
        let stops = keyResizeStops(step: step, divisions: divisions)
        let eps: CGFloat = 1e-6
        let next = signum > 0 ? stops.first { $0 > current + eps } : stops.last { $0 < current - eps }
        return next ?? plain
    }

    /// Discrete ladder of fractions the resize snaps to. Symmetric
    /// around 1/2. The base rungs are 1/N and (N-1)/N for N=2..16, and
    /// midpoints between every adjacent pair are inserted so a single
    /// press feels finer than the natural 1/N step (especially in the
    /// middle, where the gap between 1/2 and 1/3 is widest).
    static let resizeFractionLadder: [CGFloat] = {
        var base: [CGFloat] = []
        let MAX_N = 16
        for n in (2 ... MAX_N).reversed() { base.append(1.0 / CGFloat(n)) }
        for n in 3 ... MAX_N { base.append(CGFloat(n - 1) / CGFloat(n)) }
        var dense: [CGFloat] = []
        for (i, r) in base.enumerated() {
            dense.append(r)
            if i + 1 < base.count {
                dense.append((r + base[i + 1]) / 2.0)
            }
        }
        return dense
    }()

    /// Index in `resizeFractionLadder` of the rung closest to `f`.
    static func nearestLadderIndex(for f: CGFloat) -> Int {
        var bestIdx = 0
        var bestDist = abs(resizeFractionLadder[0] - f)
        for i in 1 ..< resizeFractionLadder.count {
            let d = abs(resizeFractionLadder[i] - f)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// Resize `lane` by stepping along `resizeFractionLadder`. `signum`
    /// > 0 grows; < 0 shrinks. The freed (or borrowed) weight is
    /// distributed proportionally across other used lanes. No-op if
    /// fewer than 2 used lanes (no others to absorb / donate).
    ///
    /// Both the focused lane and every other used lane are floored at
    /// `usedTotal/16` (the ladder's minimum rung) and the focused
    /// lane is also capped at `usedTotal − (count−1) · minPerLane`.
    /// Without that, grow on one lane can push others well below the
    /// floor, leaving the grid in an extreme state that takes many
    /// presses to recover from. The post-distribution repair also
    /// self-heals any prior drift below the floor.
    static func resizeLane(layout: StackingLayout, lane: Int, signum: Int) {
        let used = layout.usedLanes
        guard used.count >= 2, lane >= 0, lane < layout.shape.lanes else { return }
        var weights: [CGFloat] = []
        for l in 0 ..< layout.shape.lanes { weights.append(layout.laneWeight(lane: l)) }
        let usedTotal = used.reduce(0.0) { $0 + weights[$1] }
        guard usedTotal > 0 else { return }
        let w = weights[lane]
        guard w > 0 else { return }
        let f = w / usedTotal
        let target = stepLadder(from: f, signum: signum)
        guard target != f else { return }
        let minPer = usedTotal / 16
        let maxAllowed = usedTotal - CGFloat(used.count - 1) * minPer
        let newW = min(maxAllowed, max(minPer, target * usedTotal))
        let delta = newW - w
        guard abs(delta) > 1e-6 else { return }
        let sumOthers = usedTotal - w
        guard sumOthers > 0 else { return }
        weights[lane] = newW
        for l in used where l != lane {
            weights[l] -= delta * (weights[l] / sumOthers)
        }
        repairFloor(weights: &weights, used: used, minPer: minPer)
        if weights.contains(where: { $0 <= 0 }) { return }
        layout.setLaneWeights(weights)
    }

    /// Grow (`signum > 0`) / shrink (`signum < 0`) `lane`'s rendered width
    /// by `step` (a fraction of the lane axis), the same path the mouse
    /// resize takes (`setLaneWidth`): the other columns give or take the
    /// difference in proportion, so shrinking one grows the others and
    /// the strip fills the screen. A lone column changes on its own,
    /// clamped to `[0.1, 1.0]`, and fit-or-center re-centres it (from
    /// `fillThreshold` up it fills, so shrinking jumps below that).
    /// `axis` (the lane axis's length and the gap between columns) puts
    /// the columns' minimums in (`setLaneWidth`); without it they're left out.
    /// Returns the windows a learned minimum held back
    /// (`heldByLearnedMinimums`), for the caller to ask again.
    @discardableResult
    static func resizeLaneWidth(
        layout: StackingLayout,
        lane: Int,
        signum: Int,
        step: CGFloat = 0.1,
        axis: (full: CGFloat, innerGap: CGFloat)? = nil,
        divisions: Int? = nil,
    ) -> [WindowId: CGFloat] {
        let used = layout.usedLanes
        guard lane >= 0, lane < layout.shape.lanes, let idx = used.firstIndex(of: lane) else { return [:] }
        var weights: [CGFloat] = []
        for l in 0 ..< layout.shape.lanes { weights.append(layout.laneWeight(lane: l)) }
        let before = weights
        let screen = axis.flatMap { onScreen(layout, used: used, laneAxisFull: $0.full, innerGap: $0.innerGap) }
        let usedTotal = used.reduce(0.0) { $0 + weights[$1] }
        let cur = screen?.widths[idx] ?? weights[lane] / StackingLayout.renderedTotal(usedTotal)
        var next = gridStep(from: cur, signum: signum, step: step, divisions: divisions)
        if used.count == 1 {
            next = max(0.1, min(1.0, next))
            // Anything from `fillThreshold` up renders full width: a lone
            // full column shrinking steps straight below it, or the first
            // presses would change nothing on screen.
            if signum < 0, next >= StackingLayout.fillThreshold {
                next = StackingLayout.fillThreshold - step / 2
                // On the grid: its last line below the threshold.
                if let divisions, divisions > 0 {
                    let cell = 1 / CGFloat(divisions)
                    next = max(cell, ((StackingLayout.fillThreshold - 1e-6) / cell).rounded(.down) * cell)
                }
            }
        }
        let shares = sharesOfOthers(layout, lanes: lane ... lane, used: used, weights: before, screen: screen)
        var held: [WindowId: CGFloat] = [:]
        if let screen, let axis {
            let usable = axis.full - max(0, CGFloat(used.count - 1)) * axis.innerGap
            held = heldByLearnedMinimums(
                layout, weights: before, used: used, lanes: lane ... lane,
                width: next, screen: screen, shares: shares, usable: usable,
            )
        }
        setLaneWidth(&weights, used: used, lanes: lane ... lane, width: next, screen: screen, shares: shares)
        guard zip(before, weights).contains(where: { abs($0 - $1) > 1e-6 }) else { return held }
        layout.setLaneWeights(weights)
        layout.laneResizeShares = LaneResizeShares(lanes: lane ... lane, used: used, shares: shares, weights: weights)
        return held
    }

    /// Repair-floor pass: force every used weight to at least `minPer`,
    /// redistributing the lifted deficit proportionally from lanes /
    /// slots that are above the floor. Conserves total weight.
    static func repairFloor(weights: inout [CGFloat], used: [Int], minPer: CGFloat) {
        var deficit: CGFloat = 0
        for l in used where weights[l] < minPer {
            deficit += minPer - weights[l]
            weights[l] = minPer
        }
        guard deficit > 0 else { return }
        let donorAvailable = used.reduce(0.0) {
            $0 + max(0, weights[$1] - minPer)
        }
        guard donorAvailable > 0 else { return }
        for l in used where weights[l] > minPer {
            let avail = weights[l] - minPer
            weights[l] -= deficit * (avail / donorAvailable)
        }
    }

    /// Resize `slot` within `lane`: by `step` (a fraction of the column)
    /// when given, else along the ladder as `resizeLane` does. The other
    /// rows share out the change as a mouse drag does (`setSlotFraction`).
    static func resizeSlot(
        layout: StackingLayout,
        lane: Int,
        slot: Int,
        signum: Int,
        step: CGFloat? = nil,
        divisions: Int? = nil,
    ) {
        guard 0 <= lane, lane < layout.shape.lanes else { return }
        let slots = layout.slotCount(in: lane)
        guard slots >= 2, slot >= 0, slot < slots else { return }
        var weights: [CGFloat] = []
        for s in 0 ..< slots { weights.append(layout.slotWeight(lane: lane, slot: s)) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return }
        let w = weights[slot]
        guard w > 0 else { return }
        let f = w / total
        let target = step.map { gridStep(from: f, signum: signum, step: $0, divisions: divisions) }
            ?? stepLadder(from: f, signum: signum)
        guard target != f else { return }
        setSlotFraction(&weights, slots: slot ... slot, fraction: target)
        if weights.contains(where: { $0 <= 0 }) { return }
        layout.setSlotWeights(lane: lane, weights: weights)
    }

    private static func stepLadder(from f: CGFloat, signum: Int) -> CGFloat {
        let idx = nearestLadderIndex(for: f)
        let target = signum > 0 ? idx + 1 : idx - 1
        guard target >= 0, target < resizeFractionLadder.count else { return f }
        return resizeFractionLadder[target]
    }
}
