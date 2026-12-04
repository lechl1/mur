import AppKit
import Common

/// Mouse-driven resize for tiled windows. Preserves AeroSpace's
/// "drag any edge, the layout follows" feel — including the
/// neighbouring-column resize when the user drags a lane-axis edge.
///
/// Pipeline (matches AeroSpace's `resizeWithMouse`):
///   1. AX fires `kAXResizedNotification` — `resizedObs` enqueues a light
///      session if `isManipulatedWithMouse`.
///   2. Diff `window.getAxRect()` against `lastAppliedLayoutPhysicalRect`
///      to learn which edges moved.
///   3. `StackingResize.snap(...)` translates the drag into:
///        - a new slot-weights vector for the affected lane, AND/OR
///        - a new lane-weights vector (lane-axis drag).
///   4. Caller applies via `layout.setSlotWeights(...)` and/or
///      `layout.setLaneWeights(...)` and schedules a refresh.
///
/// Axis mapping by orientation:
///   - `.landscape`: lane axis = X, slot axis = Y. Left/right drags
///     redistribute lane weights (column widths); top/bottom drags
///     redistribute slot weights (row heights within the column).
///   - `.portrait`: lane axis = Y, slot axis = X. Top/bottom drags
///     redistribute lane weights (row heights); left/right drags
///     redistribute slot weights (column widths within the row).
///
/// Floating windows are out of scope — they keep AeroSpace's free-form
/// pixel resize.
enum StackingResize {
    struct Edges: OptionSet {
        let rawValue: Int
        static let left   = Edges(rawValue: 1 << 0)
        static let right  = Edges(rawValue: 1 << 1)
        static let top    = Edges(rawValue: 1 << 2)
        static let bottom = Edges(rawValue: 1 << 3)
    }

    struct DragSample {
        let layout: StackingLayout
        let windowId: WindowId
        let lastAppliedRect: Rect
        let currentRect: Rect
        let available: Rect
        let innerGap: CGFloat
    }

    /// Result of a successful drag. May carry slot weights, lane weights,
    /// both (if user dragged a corner), or nil-result for no-op drags.
    struct ResizeResult {
        /// New slot-weights vector for `slotLane` (nil if no slot-axis drag).
        let slotLane: Int?
        let slotWeights: [CGFloat]?
        /// New lane-weights vector for the whole layout (nil if no lane-axis drag).
        let laneWeights: [CGFloat]?
        /// The windows a learned minimum held back, with the width the
        /// drag wanted for them (`heldByLearnedMinimums`).
        var heldWindows: [WindowId: CGFloat] = [:]

        var isEmpty: Bool { slotWeights == nil && laneWeights == nil }
    }

    /// Detect dragged edges, epsilon-tolerant.
    static func detectEdges(_ s: DragSample, epsilon: CGFloat = 1.0) -> Edges {
        var e: Edges = []
        if abs(s.lastAppliedRect.minX - s.currentRect.minX) > epsilon { e.insert(.left) }
        if abs(s.lastAppliedRect.maxX - s.currentRect.maxX) > epsilon { e.insert(.right) }
        if abs(s.lastAppliedRect.minY - s.currentRect.minY) > epsilon { e.insert(.top) }
        if abs(s.lastAppliedRect.maxY - s.currentRect.maxY) > epsilon { e.insert(.bottom) }
        return e
    }

    /// Compute new lane-weights and/or slot-weights from the drag.
    /// Returns nil if nothing changed.
    static func snap(_ sample: DragSample) -> ResizeResult? {
        guard let span = sample.layout.placements[sample.windowId] else { return nil }
        let edges = detectEdges(sample)
        if edges.isEmpty { return nil }

        let orientation = sample.layout.shape.orientation

        // Pull out per-axis touched flags and extents. Convention:
        //   *Low  = "low end" edge → top in landscape Y / left in portrait X.
        //   *High = "high end" edge → bottom or right.
        let slotLow: Bool, slotHigh: Bool
        let laneLow: Bool, laneHigh: Bool
        let slotAxisExtent: CGFloat, laneAxisExtent: CGFloat
        switch orientation {
            case .landscape:
                slotLow  = edges.contains(.top)
                slotHigh = edges.contains(.bottom)
                laneLow  = edges.contains(.left)
                laneHigh = edges.contains(.right)
                slotAxisExtent = sample.available.height
                laneAxisExtent = sample.available.width
            case .portrait:
                slotLow  = edges.contains(.left)
                slotHigh = edges.contains(.right)
                laneLow  = edges.contains(.top)
                laneHigh = edges.contains(.bottom)
                slotAxisExtent = sample.available.width
                laneAxisExtent = sample.available.height
        }

        // -- slot-axis resize: the other rows give or take -----------
        // As for columns, and as the keyboard does (`resizeSlot`): the
        // dragged rows' new height comes from their new rendered extent,
        // and every other row of the column gives or takes the difference
        // in proportion (`setSlotFraction`) — not only the neighbour at
        // the dragged edge. For multi-lane spans, slot weights are
        // read/written on `lane0` (canonical); resolveRect uses lane0's
        // slot weights too, so the visual feedback stays consistent.
        var resultSlotLane: Int? = nil
        var resultSlotWeights: [CGFloat]? = nil
        if slotLow || slotHigh {
            let lane = span.lane0
            let slots = sample.layout.slotCount(in: lane)
            if slots > 1 {
                var weights: [CGFloat] = []
                for s in 0 ..< slots { weights.append(sample.layout.slotWeight(lane: lane, slot: s)) }
                let total = weights.reduce(0, +)
                let usable = slotAxisExtent - max(0, CGFloat(slots - 1)) * sample.innerGap
                if total > 0 && usable > 0 {
                    let newExtent = orientation == .landscape
                        ? sample.currentRect.height : sample.currentRect.width
                    setSlotFraction(&weights, slots: span.slot0 ... span.slot1, fraction: newExtent / usable)
                    resultSlotLane = lane
                    resultSlotWeights = weights
                }
            }
        }

        // -- lane-axis resize: the other columns give or take --------
        // The dragged column's new width comes from its new rendered
        // extent; what it gains or loses the other used columns give or
        // take, in proportion to their widths (`setLaneWidth`), so the
        // strip fills the screen. A lone column has no one to trade with:
        // it takes the width outright and fit-or-center re-centres it.
        var resultLaneWeights: [CGFloat]? = nil
        var heldWindows: [WindowId: CGFloat] = [:]
        if (laneLow || laneHigh), sample.layout.usedLanes.contains(span.lane0) {
            let used = sample.layout.usedLanes
            // Any lane-axis edge resizes the column — including the OUTER
            // edge of an edge column (left edge of the left-most column /
            // right edge of the right-most).
            let usable = laneAxisExtent - max(0, CGFloat(used.count - 1)) * sample.innerGap
            if usable > 0 {
                var weights: [CGFloat] = (0 ..< sample.layout.shape.lanes)
                    .map { sample.layout.laneWeight(lane: $0) }
                let newExtent = orientation == .landscape
                    ? sample.currentRect.width : sample.currentRect.height
                let screen = onScreen(sample.layout, used: used, laneAxisFull: laneAxisExtent, innerGap: sample.innerGap)
                let lanes = span.lane0 ... span.lane1
                let shares = sharesOfOthers(sample.layout, lanes: lanes, used: used, weights: weights, screen: screen)
                if let screen {
                    heldWindows = heldByLearnedMinimums(
                        sample.layout, weights: weights, used: used, lanes: lanes,
                        width: newExtent / usable, screen: screen, shares: shares, usable: usable,
                    )
                }
                setLaneWidth(&weights, used: used, lanes: lanes, width: newExtent / usable, screen: screen, shares: shares)
                sample.layout.laneResizeShares = LaneResizeShares(lanes: lanes, used: used, shares: shares, weights: weights)
                resultLaneWeights = weights
            }
        }

        let result = ResizeResult(
            slotLane: resultSlotLane,
            slotWeights: resultSlotWeights,
            laneWeights: resultLaneWeights,
            heldWindows: heldWindows,
        )
        return result.isEmpty ? nil : result
    }

    /// The narrowest a column gets from a resize, as a fraction of the lane axis.
    static let minLaneWidth: CGFloat = 0.05

    /// The used columns as they are on screen, as fractions of the lane
    /// axis without gaps: their rendered widths (`laneExtents`, which widens
    /// a column to its window's minimum) and those minimums.
    struct OnScreen {
        let widths: [CGFloat]
        let minimums: [CGFloat]
    }

    static func onScreen(_ layout: StackingLayout, used: [Int], laneAxisFull: CGFloat, innerGap: CGFloat) -> OnScreen? {
        let usable = laneAxisFull - max(0, CGFloat(used.count - 1)) * innerGap
        guard usable > 0 else { return nil }
        let extents = layout.laneExtents(used: used, laneAxisFull: laneAxisFull, innerGap: innerGap).extents
        return OnScreen(
            widths: extents.map { $0 / usable },
            minimums: layout.laneMinimums(used: used, usable: usable).map { $0 / usable },
        )
    }

    /// The share of the room each other column had on screen when the
    /// resize of `lanes` began (`setLaneWidth`). Kept while the same column
    /// is resized again and nothing else touched the widths (`weights`
    /// are the ones that resize stored), so a column held at its minimum
    /// doesn't skew the shares for the next step.
    struct LaneResizeShares {
        let lanes: ClosedRange<Int>
        let used: [Int]
        let shares: [Int: CGFloat]
        let weights: [CGFloat]
    }

    /// The other columns' shares for resizing `lanes`: the ones remembered
    /// from the steps before (`LaneResizeShares`), else their widths on
    /// `screen` (else `w / renderedTotal`) over their total.
    static func sharesOfOthers(
        _ layout: StackingLayout,
        lanes: ClosedRange<Int>,
        used: [Int],
        weights: [CGFloat],
        screen: OnScreen?,
    ) -> [Int: CGFloat] {
        if let m = layout.laneResizeShares, m.lanes == lanes, m.used == used, m.weights.count == weights.count,
           zip(m.weights, weights).allSatisfy({ abs($0 - $1) < 1e-9 })
        {
            return m.shares
        }
        let denom = StackingLayout.renderedTotal(used.reduce(0.0) { $0 + weights[$1] })
        let widths = used.enumerated().map { i, l in screen?.widths[i] ?? weights[l] / denom }
        let others = used.indices.filter { !lanes.contains(used[$0]) }
        let total = others.reduce(CGFloat(0)) { $0 + widths[$1] }
        guard total > 0 else { return [:] }
        return Dictionary(uniqueKeysWithValues: others.map { (used[$0], widths[$0] / total) })
    }

    /// Give `lanes` (one column, possibly spanning several lanes) the
    /// rendered `width`, a fraction of the lane axis. Used lanes are first
    /// snapshotted at their widths on `screen` (else `w / renderedTotal`),
    /// so nothing jumps: a column held wider than its weight by its
    /// window's minimum starts from the width it shows. The other used
    /// columns then take what is left of the whole axis, each its share
    /// of it (`shares`, else their widths now): shrinking one grows the
    /// others, growing one shrinks them, and the strip fills the screen
    /// edge to edge — a centred strip narrower than the screen fills it on
    /// the first resize. Every column is floored at `minLaneWidth` and at
    /// its minimum on `screen`: a column at its minimum stays there and the
    /// others give the rest, and once the room grows back each gets its
    /// share again. Its stored weight used to shrink below the minimum it
    /// kept rendering at, and growing it back only raised a weight still
    /// under that minimum: the column never widened again. Shares taken
    /// from the widths of each step instead kept what the column at its
    /// minimum had taken from the others. With no other column (a lone
    /// one), the width is taken outright, capped at the full axis.
    static func setLaneWidth(
        _ weights: inout [CGFloat],
        used: [Int],
        lanes: ClosedRange<Int>,
        width: CGFloat,
        screen: OnScreen? = nil,
        shares: [Int: CGFloat]? = nil,
    ) {
        let usedTotal = used.reduce(0.0) { $0 + weights[$1] }
        let denom = StackingLayout.renderedTotal(usedTotal)
        var floors: [Int: CGFloat] = [:]
        for (i, l) in used.enumerated() {
            weights[l] = screen?.widths[i] ?? weights[l] / denom
            floors[l] = max(minLaneWidth, screen?.minimums[i] ?? 0)
        }
        let span = lanes.filter { used.contains($0) }
        let others = used.filter { !lanes.contains($0) }
        guard !span.isEmpty else { return }
        let count = CGFloat(span.count)
        guard !others.isEmpty else {
            let perLane = max(minLaneWidth, min(1.0, width) / count)
            for l in span { weights[l] = perLane }
            return
        }
        let total: CGFloat = 1
        let spanFloor = span.reduce(CGFloat(0)) { $0 + floors[$1, default: minLaneWidth] }
        let othersFloor = others.reduce(CGFloat(0)) { $0 + floors[$1, default: minLaneWidth] }
        let newSpan = max(spanFloor, min(total - othersFloor, width))
        for l in span { weights[l] = newSpan / count }
        if let shares { for l in others { weights[l] = shares[l, default: 0] } }
        shareInProportion(&weights, lanes: others, room: total - newSpan, floors: floors)
    }

    /// The windows whose LEARNED minimum (`minimumSizes`) holds this resize
    /// back, each with the width (points along the lane axis) the resize
    /// would give its column without it. The same resize as `setLaneWidth`,
    /// run again with only the floor every window has (`minimumWindowWidth`):
    /// a column that comes out narrower is held by a minimum the fill check
    /// learned, and a learned minimum can be wrong. Brave, busy for a
    /// moment, was learned 968pt wide, takes 600pt, and its column never
    /// gave the room another column was grown into. `probeLearnedMinimums`
    /// asks those windows again.
    static func heldByLearnedMinimums(
        _ layout: StackingLayout,
        weights: [CGFloat],
        used: [Int],
        lanes: ClosedRange<Int>,
        width: CGFloat,
        screen: OnScreen,
        shares: [Int: CGFloat]?,
        usable: CGFloat,
    ) -> [WindowId: CGFloat] {
        guard usable > 0, used.count == screen.minimums.count else { return [:] }
        let landscape = layout.shape.orientation == .landscape
        let floor = landscape ? layout.sharedMinimumWidth(count: used.count, usable: usable) / usable : 0
        var held = weights
        setLaneWidth(&held, used: used, lanes: lanes, width: width, screen: screen, shares: shares)
        var free = weights
        let floorOnly = OnScreen(widths: screen.widths, minimums: screen.minimums.map { min($0, floor) })
        setLaneWidth(&free, used: used, lanes: lanes, width: width, screen: floorOnly, shares: shares)
        var result: [WindowId: CGFloat] = [:]
        for lane in used where free[lane] < held[lane] - 1e-6 {
            let wanted = free[lane] * usable
            for id in layout.windows(in: lane) {
                guard let span = layout.placements[id], span.lane0 == span.lane1, let size = layout.minimumSizes[id],
                      (landscape ? size.width : size.height) > wanted + 1 else { continue }
                result[id] = wanted
            }
        }
        return result
    }

    /// Scale `lanes` in proportion to fill `room`, pinning each one that
    /// would fall below its floor at the floor and sharing what is left
    /// among the rest, until nothing new is pinned.
    private static func shareInProportion(_ weights: inout [CGFloat], lanes: [Int], room: CGFloat, floors: [Int: CGFloat]) {
        let base = Dictionary(uniqueKeysWithValues: lanes.map { ($0, weights[$0]) })
        var pinned = Set<Int>()
        while true {
            let pinnedTotal = pinned.reduce(CGFloat(0)) { $0 + floors[$1, default: minLaneWidth] }
            let free = lanes.filter { !pinned.contains($0) }
            let freeTotal = free.reduce(CGFloat(0)) { $0 + base[$1, default: 0] }
            let k = freeTotal > 0 ? max(0, room - pinnedTotal) / freeTotal : 0
            let newlyPinned = free.filter { base[$0, default: 0] * k < floors[$0, default: minLaneWidth] }
            for l in lanes { weights[l] = pinned.contains(l) ? floors[l, default: minLaneWidth] : base[l, default: 0] * k }
            if newlyPinned.isEmpty { return }
            pinned.formUnion(newlyPinned)
        }
    }

    /// Give `slots` (one window, possibly spanning several rows) the
    /// fraction `fraction` of its column. The other rows give or take the
    /// difference in proportion to their heights, and every row keeps at
    /// least 1/16 of the column. The keyboard (`resizeSlot`) and the
    /// mouse (`snap`) both resize rows through this, so they share out
    /// the same way.
    static func setSlotFraction(_ weights: inout [CGFloat], slots: ClosedRange<Int>, fraction: CGFloat) {
        guard slots.lowerBound >= 0, slots.upperBound < weights.count else { return }
        let total = weights.reduce(0, +)
        let others = weights.indices.filter { !slots.contains($0) }
        let spanNow = slots.reduce(CGFloat(0)) { $0 + weights[$1] }
        let othersNow = total - spanNow
        guard total > 0, !others.isEmpty, spanNow > 0, othersNow > 0 else { return }
        let minPer = total / 16
        let newSpan = min(total - CGFloat(others.count) * minPer, max(CGFloat(slots.count) * minPer, fraction * total))
        for s in slots { weights[s] *= newSpan / spanNow }
        for s in others { weights[s] *= (total - newSpan) / othersNow }
        repairFloor(weights: &weights, used: others, minPer: minPer)
    }
}

// NB: floating windows keep AeroSpace's free-form pixel resize — the
// `Window.lastFloatingSize` path above is unchanged.
