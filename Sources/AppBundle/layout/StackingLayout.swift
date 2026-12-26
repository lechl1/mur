import AppKit
import Common

// MARK: - Orientation

/// Which axis is the "rigid" lane axis.
/// - `.landscape`: lanes run left→right (columns); slots within a lane run top→bottom (rows).
/// - `.portrait`: lanes run top→bottom (rows); slots within a lane run left→right (columns).
enum LayoutOrientation: String, Hashable, Codable {
    case landscape
    case portrait

    /// Pick orientation from a monitor rect. Square monitors map to landscape.
    static func forMonitor(width: CGFloat, height: CGFloat) -> LayoutOrientation {
        width >= height ? .landscape : .portrait
    }
}

// MARK: - LayoutShape

/// Rigid-axis cardinality. The model has `lanes` rigid lanes; slot counts
/// per lane are dynamic and derived from `StackingLayout.placements`.
struct LayoutShape: Equatable, Hashable, Codable {
    let orientation: LayoutOrientation
    let lanes: Int

    init(orientation: LayoutOrientation, lanes: Int) {
        precondition(lanes >= 1, "LayoutShape requires lanes >= 1, got \(lanes)")
        self.orientation = orientation
        self.lanes = lanes
    }

    static let landscapeDefault = LayoutShape(orientation: .landscape, lanes: 6)
    static let portraitDefault  = LayoutShape(orientation: .portrait,  lanes: 6)
}

// MARK: - TileSpan

/// A rectangular span of cells in the grid: `lane0..lane1` along the
/// rigid lane axis, `slot0..slot1` along the flexible slot axis.
///
/// Naming is orientation-neutral: in landscape, lanes are columns and
/// slots are rows; in portrait, lanes are rows and slots are columns.
/// Single-lane spans (the common case) have `lane0 == lane1`. Multi-lane
/// spans cover a contiguous run of lanes — used by `stacking-resize` to
/// grow a window from 1 → 2 → 3 lanes as it moves toward an edge.
struct TileSpan: Equatable, Hashable {
    let lane0: Int
    let lane1: Int
    let slot0: Int
    let slot1: Int

    init(lane0: Int, lane1: Int, slot0: Int, slot1: Int) {
        precondition(lane0 <= lane1, "TileSpan: lane0 (\(lane0)) must be <= lane1 (\(lane1))")
        precondition(slot0 <= slot1, "TileSpan: slot0 (\(slot0)) must be <= slot1 (\(slot1))")
        self.lane0 = lane0
        self.lane1 = lane1
        self.slot0 = slot0
        self.slot1 = slot1
    }

    /// Backward-compatible single-lane initializer. Equivalent to
    /// `TileSpan(lane0: lane, lane1: lane, slot0:..., slot1:...)`.
    init(lane: Int, slot0: Int, slot1: Int) {
        self.init(lane0: lane, lane1: lane, slot0: slot0, slot1: slot1)
    }

    /// A single cell at `(lane, slot)`.
    static func single(lane: Int, slot: Int) -> TileSpan {
        TileSpan(lane0: lane, lane1: lane, slot0: slot, slot1: slot)
    }

    /// First slot of a fresh lane — used for "place this window alone in this lane."
    static func soleSlot(lane: Int) -> TileSpan {
        TileSpan(lane0: lane, lane1: lane, slot0: 0, slot1: 0)
    }

    /// Number of lanes covered along the lane axis.
    var laneCount: Int { lane1 - lane0 + 1 }
    /// True iff this span covers a single lane.
    var isSingleLane: Bool { lane0 == lane1 }
}

// MARK: - StackingLayout

typealias WindowId = UInt32

/// Per-workspace layout. Rigid `lanes`; flexible per-lane slot counts and
/// weights. Replaces AeroSpace's tree of `TilingContainer`s.
final class StackingLayout {
    /// Default absolute width of a column, as a fraction of the lane-axis
    /// extent (see fit-or-center in `resolveRect`). Below 0.5 so that even
    /// TWO columns don't fill the screen — they render at their natural
    /// width and the group CENTERS with visible slack (naru carousel-
    /// disabled feel), rather than stretching edge to edge. At 0.4: one
    /// column → 40% centered, two → 80% centered, three → 120% shrink to
    /// fit. Tune here to make columns wider/narrower by default.
    static let defaultColumnWidth: CGFloat = 0.4

    private(set) var shape: LayoutShape

    /// All tiled windows and their current span.
    private(set) var placements: [WindowId: TileSpan] = [:]

    /// Stacking order, back→front. Updated on focus and on placement.
    private(set) var zOrder: [WindowId] = []

    /// Per-lane slot weights, sized to `slotCount(in: lane)` lazily.
    /// Default weight is 1.0. Mutated by mouse-resize along the slot axis.
    private var slotWeights: [Int: [CGFloat]] = [:]

    /// `sizeLimits`: every workspace shares `windowSizeLimits`; a layout
    /// made on its own (a test) gets a store of its own.
    init(shape: LayoutShape = .landscapeDefault, sizeLimits: WindowSizeLimits = WindowSizeLimits()) {
        self.shape = shape
        self.sizeLimits = sizeLimits
    }

    var isEmpty: Bool { placements.isEmpty }

    // MARK: Mutation

    /// Place or move a window to `requested`. Slot indices may exceed
    /// the current `slotCount(in:)` — the lane grows on demand. Lane
    /// indices are clamped to `0..<shape.lanes` (the lane axis is
    /// rigid; bloom-style moves never go past it). The window is
    /// promoted to the top of `zOrder`.
    ///
    /// **Remembered-size rebalance.** When a *moved* window lands in
    /// a brand-new lane (insert-between / extract), the new lane gets
    /// the moved window's previous lane weight so its rendered column
    /// width is preserved. Surviving lanes keep their relative
    /// proportions and shrink so the total fills the screen. Same on
    /// the slot axis when a move lands in a fresh slot. Newly-opened
    /// windows (no `oldSpan`) get the default 1.0 weight, no rebalance.
    func place(_ windowId: WindowId, at requested: TileSpan) {
        guard requested.lane0 >= 0, requested.lane1 < shape.lanes else {
            remove(windowId)
            return
        }
        // Snapshot OLD state for the lane-axis remembered-size rebalance.
        let oldUsedLanes = Set(usedLanes)
        let oldLaneWeightsByIdx: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        let oldUsedSum = oldUsedLanes.reduce(0.0) { $0 + oldLaneWeightsByIdx[$1] }
        let oldSpan = placements[windowId]
        let oldFocusedLaneWeight: CGFloat? = oldSpan.map { oldLaneWeightsByIdx[$0.lane0] }
        let oldSlotCountInTargetLane = oldUsedLanes.contains(requested.lane0)
            ? slotCount(in: requested.lane0) : 0

        // mur — ONE WINDOW PER CELL. If another window already occupies the
        // requested cell, push it — and everything below it in that lane —
        // down a slot so the newcomer INSERTS instead of landing exactly on
        // top. Two windows sharing a cell get identical rects and render as
        // one window swallowing the other: that's the "new window jumps and
        // overlaps the one that was there" symptom. Callers that compute a
        // free slot themselves are unaffected (nothing to shift).
        let collides = placements.contains { id, span in
            id != windowId
                && span.lane0 <= requested.lane1 && requested.lane0 <= span.lane1
                && span.slot0 <= requested.slot1 && requested.slot0 <= span.slot1
        }
        if collides {
            for (id, span) in placements where id != windowId
                && span.lane0 <= requested.lane1 && requested.lane0 <= span.lane1
                && span.slot1 >= requested.slot0
            {
                placements[id] = TileSpan(
                    lane0: span.lane0, lane1: span.lane1,
                    slot0: span.slot0 + 1, slot1: span.slot1 + 1,
                )
            }
        }
        placements[windowId] = requested
        for lane in requested.lane0 ... requested.lane1 {
            ensureSlotWeightsCapacity(lane: lane, upTo: requested.slot1)
        }
        if let old = oldSpan {
            for lane in old.lane0 ... old.lane1 where lane < requested.lane0 || lane > requested.lane1 {
                compactLaneIfNeeded(lane)
            }
        }
        zOrder.removeAll { $0 == windowId }
        zOrder.append(windowId)

        // Lane-axis rebalance: moved into a brand-new lane.
        if !oldUsedLanes.contains(requested.lane0),
           let w = oldFocusedLaneWeight, w > 0, oldUsedSum > w
        {
            rebalanceForNewLaneRemembering(requested.lane0, oldFocusedWeight: w)
        }
        // Slot-axis rebalance: moved into a fresh slot of an existing
        // lane. The new slot gets `1/N` of the lane height (landscape)
        // / row width (portrait); the other slots keep their relative
        // proportions and shrink to a combined `(N-1)/N` share.
        else if requested.slot0 >= oldSlotCountInTargetLane {
            rebalanceForNewSlot1OverN(in: requested.lane0, requested.slot0)
        }
        compactGaps()
        normalizeWeights()
    }

    /// Self-heal: enforce the `usedTotal/16` floor on every used lane
    /// and on the slot weights of each used lane. Without this a prior
    /// extreme grow can leave non-focused lanes / slots well below the
    /// ladder's minimum, making the grid feel "stuck" — many presses
    /// then needed to recover. Total per axis is conserved.
    func normalizeWeights() {
        let used = usedLanes
        if used.count >= 2 {
            var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
            let usedTotal = used.reduce(0.0) { $0 + weights[$1] }
            if usedTotal > 0 {
                let minPer = usedTotal / 16
                applyFloor(&weights, indices: used, minPer: minPer)
                if weights.allSatisfy({ $0 > 0 }) {
                    setLaneWeights(weights)
                }
            }
        }
        for lane in used {
            let slots = slotCount(in: lane)
            guard slots >= 2 else { continue }
            var w: [CGFloat] = (0 ..< slots).map { slotWeight(lane: lane, slot: $0) }
            let total = w.reduce(0, +)
            guard total > 0 else { continue }
            let minPer = total / 16
            applyFloor(&w, indices: Array(0 ..< slots), minPer: minPer)
            if w.allSatisfy({ $0 > 0 }) {
                setSlotWeights(lane: lane, weights: w)
            }
        }
    }

    private func applyFloor(_ weights: inout [CGFloat], indices: [Int], minPer: CGFloat) {
        var deficit: CGFloat = 0
        for i in indices where weights[i] < minPer {
            deficit += minPer - weights[i]
            weights[i] = minPer
        }
        guard deficit > 0 else { return }
        let donorAvailable = indices.reduce(0.0) { $0 + max(0, weights[$1] - minPer) }
        guard donorAvailable > 0 else { return }
        for i in indices where weights[i] > minPer {
            let avail = weights[i] - minPer
            weights[i] -= deficit * (avail / donorAvailable)
        }
    }

    /// New slot gets `1/N` of the lane axis; other slots in the lane
    /// keep their relative proportions and shrink to `(N-1)/N` total.
    private func rebalanceForNewSlot1OverN(in lane: Int, _ newSlotIdx: Int) {
        guard 0 <= lane, lane < shape.lanes else { return }
        let slots = slotCount(in: lane)
        guard slots >= 2, 0 <= newSlotIdx, newSlotIdx < slots else { return }
        var weights: [CGFloat] = (0 ..< slots).map { slotWeight(lane: lane, slot: $0) }
        let othersOldSum = (0 ..< slots).filter { $0 != newSlotIdx }.reduce(0.0) { $0 + weights[$1] }
        guard othersOldSum > 0 else { return }
        let n = CGFloat(slots)
        weights[newSlotIdx] = 1.0
        for s in 0 ..< slots where s != newSlotIdx {
            weights[s] = weights[s] * (n - 1) / othersOldSum
        }
        setSlotWeights(lane: lane, weights: weights)
    }

    /// Set the new lane's ABSOLUTE width to the moved window's previous
    /// lane width and leave every other column's width untouched.
    ///
    /// In the fit-or-center model the used total is NOT conserved: the new
    /// column simply adds its width and `resolveRect` re-centres (or
    /// shrinks-to-fill if the total then exceeds 1). The old fill model
    /// instead scaled the survivors to conserve the total, which made every
    /// column shrink a little on each move into a new lane — the cause of
    /// "columns keep shrinking when moving windows around".
    private func rebalanceForNewLaneRemembering(_ newLaneIdx: Int, oldFocusedWeight w: CGFloat) {
        guard 0 <= newLaneIdx, newLaneIdx < shape.lanes, w > 0 else { return }
        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        weights[newLaneIdx] = w
        setLaneWeights(weights)
    }

    /// Grow `lane`'s weight so its rendered main-axis size hits at
    @discardableResult
    func remove(_ windowId: WindowId) -> TileSpan? {
        guard let span = placements[windowId] else { return nil }
        // A column that loses its last window hands its width to the
        // survivors — see `redistributeWidthOfClosingLanes`. Computed
        // BEFORE the removal, while the lane still knows it holds only
        // this window.
        let closing = (span.lane0 ... span.lane1).filter { windows(in: $0).count == 1 }
        redistributeWidthOfClosingLanes(closing)
        placements.removeValue(forKey: windowId)
        zOrder.removeAll { $0 == windowId }
        for lane in span.lane0 ... span.lane1 { compactLaneIfNeeded(lane) }
        compactGaps()
        return span
    }

    /// mur — A CLOSING COLUMN'S SPACE GOES BACK TO THE SURVIVORS, WHICH
    /// THEN FILL THE SCREEN.
    ///
    /// When the last window in a column goes away, the remaining columns
    /// scale up **proportionally** until they cover the whole lane axis:
    /// no gap where the column was, and no slack at the edges either. They
    /// keep their sizes relative to each other, so a column that was twice
    /// its neighbour still is.
    ///
    /// One scale factor does it: normalise the surviving weights so they
    /// sum to exactly 1. `resolveRect` renders lane `i` at
    /// `w_i / renderedTotal(total)`, so a total of 1 means the strip starts at the
    /// left edge and ends at the right one.
    ///
    /// This deliberately overrides fit-or-center ON CLOSE. Opening columns
    /// still centres a narrow strip — that is the naru feel and it stays —
    /// but a close is the one moment where leaving the screen part-empty
    /// reads as mur failing to react rather than as a layout choice.
    ///
    /// Called before the removal, with the lanes that are about to become
    /// empty. No-op when nothing survives (the workspace is emptying) — the
    /// last column's weight is left alone so a re-opened window starts from
    /// a sane width rather than inheriting the whole strip.
    private func redistributeWidthOfClosingLanes(_ closingLanes: [Int]) {
        let used = usedLanes
        let closing = Set(closingLanes).intersection(used)
        let survivors = used.filter { !closing.contains($0) }
        guard !closing.isEmpty, !survivors.isEmpty else { return }

        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        let survivingTotal = survivors.reduce(0.0) { $0 + weights[$1] }
        guard survivingTotal > 0 else { return }

        // Normalise to exactly 1: survivors keep their proportions and
        // together cover the axis. This also stops the stored total from
        // ratcheting upward over a long session of opening and closing
        // columns, since every close lands back on 1.
        for l in survivors { weights[l] /= survivingTotal }
        setLaneWeights(weights)
    }

    /// mur — where a window stood before macOS took it out of the grid
    /// (hidden app, minimize, native fullscreen), recorded as the windows
    /// AROUND it rather than as indices: the indices are compacted away the
    /// moment its cell is freed, while its neighbours stay put. Nearest
    /// first in every list.
    struct ParkedCell: Codable {
        let above: [WindowId]
        let below: [WindowId]
        let left: [[WindowId]]
        let right: [[WindowId]]
        let laneWeight: CGFloat
        /// Total width of the strip while the window was in it. `nil` for a
        /// window OPENING into a remembered spot: the others then shrink to
        /// make room only if they already fill the screen.
        let stripTotal: CGFloat?
        /// Where windows were relative to it, recorded while both were on
        /// screen (`RelativeOffset`), over what the lists above say. Set for
        /// a window coming back into its spot in the saved arrangement; nil
        /// in files written before it existed.
        var relative: [WindowId: RelativeOffset]? = nil

        /// Every window around it, with where it was: the lists above as
        /// offsets (the nearest window above is a slot up, the column on
        /// its left a lane left), then `relative` over them.
        var offsets: [WindowId: RelativeOffset] {
            var out: [WindowId: RelativeOffset] = [:]
            for (i, id) in above.enumerated() { out[id] = RelativeOffset(lanes: 0, slots: -(i + 1)) }
            for (i, id) in below.enumerated() { out[id] = RelativeOffset(lanes: 0, slots: i + 1) }
            for (i, column) in left.enumerated() {
                for id in column { out[id] = RelativeOffset(lanes: -(i + 1), slots: 0) }
            }
            for (i, column) in right.enumerated() {
                for id in column { out[id] = RelativeOffset(lanes: i + 1, slots: 0) }
            }
            for (id, offset) in relative ?? [:] { out[id] = offset }
            return out
        }
    }

    private var parked: [WindowId: ParkedCell] = [:]

    /// Take a window out of the grid, remembering where it was so `unpark`
    /// can put it back. Without this a window coming back from ⌘H /
    /// minimize / fullscreen re-registered like a brand-new one and was
    /// stacked under whichever column had focus — windows moving around
    /// every time an app was hidden and shown again.
    func park(_ windowId: WindowId) {
        guard let cell = cell(of: windowId) else { return }
        parked[windowId] = cell
        remove(windowId)
    }

    /// Where `windowId` is, by the windows around it: what `park` records.
    func cell(of windowId: WindowId) -> ParkedCell? {
        guard let span = placements[windowId] else { return nil }
        let mates = windows(in: span.lane0).filter { $0 != windowId }
        let used = usedLanes
        return ParkedCell(
            above: mates.filter { (placements[$0]?.slot0 ?? 0) < span.slot0 }.reversed(),
            below: mates.filter { (placements[$0]?.slot0 ?? 0) > span.slot0 },
            left: used.filter { $0 < span.lane0 }.reversed().map { windows(in: $0) },
            right: used.filter { $0 > span.lane1 }.map { windows(in: $0) },
            laneWeight: laneWeight(lane: span.lane0),
            stripTotal: used.reduce(0.0) { $0 + laneWeight(lane: $1) },
        )
    }

    /// Place `windowId` at a column and row by index, for when none of the
    /// windows that were around it is left (`placeBeside` failed). A window
    /// that had column mates joins the `column`th column as its `row`th
    /// row; one alone in its column gets a column of its own at `column`,
    /// at `laneWeight` (an equal share when the others fill the screen).
    /// Indices past the end land last.
    func placeAt(_ windowId: WindowId, column: Int, row: Int, ownColumn: Bool, laneWeight width: CGFloat) {
        guard placements[windowId] == nil else { return }
        let used = usedLanes
        let at: Int? = used.indices.contains(column) ? used[column] : nil
        if !ownColumn, let lane = at {
            place(windowId, at: .single(lane: lane, slot: min(max(0, row), slotCount(in: lane))))
            return
        }
        let existing = used.map { laneWeight(lane: $0) }
        let lane: Int
        if let at {
            insertLane(at: at)
            lane = at
        } else {
            let next = (used.last ?? -1) + 1
            lane = next < shape.lanes ? next : appendLane()
        }
        place(windowId, at: .soleSlot(lane: lane))
        setLaneAbsoluteWidth(Self.widthForNewColumn(natural: width, existing: existing), lane: lane)
    }

    func forgetParked(_ windowId: WindowId) {
        parked.removeValue(forKey: windowId)
    }

    /// Put a parked window back among the windows it was parked next to,
    /// where all of them say it was (`placeRelative`): a row of its old
    /// column, or a column of its own between the columns that were on its
    /// left and right. Its own column gets its old width back,
    /// and the others go back to the total they had — the close handed its
    /// width to them, this hands it back. `false` when none of those
    /// windows is still here: the caller places it like a new window.
    func unpark(_ windowId: WindowId) -> Bool {
        guard let cell = parked.removeValue(forKey: windowId) else { return false }
        return placeBeside(windowId, cell)
    }

    /// Place `windowId` at the spot `cell` describes — see `unpark`.
    func placeBeside(_ windowId: WindowId, _ cell: ParkedCell) -> Bool {
        placeRelative(windowId, cell.offsets, laneWeight: cell.laneWeight, stripTotal: cell.stripTotal)
    }

    /// mur — PUT A WINDOW BACK AMONG ALL THE WINDOWS IT REMEMBERS, not
    /// beside the first one found. `offsets` says where each window was
    /// seen from this one; the spot that puts the fewest of those on the
    /// wrong side, then keeps their distances closest, wins
    /// (`RelativePosition.bestPlacement`). Anchoring on the nearest
    /// neighbour alone put a window right of it, or under it, whatever the
    /// others said. A row joins its column; a column of its own gets
    /// `laneWeight`, and the others go back to the total they had
    /// (`stripTotal`), or make room only if they fill the screen. `false`
    /// when none of those windows is here: the caller places it like a new
    /// window.
    func placeRelative(
        _ windowId: WindowId,
        _ offsets: [WindowId: RelativeOffset],
        laneWeight width: CGFloat,
        stripTotal: CGFloat?,
    ) -> Bool {
        guard placements[windowId] == nil, let spot = relativeSpot(offsets) else { return false }
        switch spot {
            case .row(let lane, let slot):
                place(windowId, at: .single(lane: lane, slot: slot))
            case .ownLane(let lane):
                if lane >= shape.lanes {
                    _ = appendLane()
                } else if usedLanes.contains(lane) {
                    insertLane(at: lane)
                }
                let others = usedLanes
                place(windowId, at: .soleSlot(lane: lane))
                var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
                let othersTotal = others.reduce(0.0) { $0 + weights[$1] }
                let othersTarget = stripTotal.map { $0 - width }
                    ?? (othersTotal >= Self.fillThreshold - 1e-6 ? 1 - width : othersTotal)
                if othersTotal > 0, othersTarget > 0 {
                    for l in others { weights[l] *= othersTarget / othersTotal }
                }
                weights[lane] = width
                setLaneWeights(weights)
        }
        return true
    }

    /// Where a window goes among the windows here, by where `offsets` says
    /// each of them was seen from it (`RelativePosition.bestPlacement`), as
    /// lane and slot numbers of this grid: a row inserted at `slot` of
    /// `lane`, or a lane of its own inserted at `lane` (one past the last
    /// used lane: after them). nil when none of those windows is here.
    func relativeSpot(_ offsets: [WindowId: RelativeOffset]) -> RelativeSpot? {
        let used = usedLanes.filter { lane in windows(in: lane).contains { placements[$0]?.lane0 == lane } }
        let mates = used.map { lane in windows(in: lane).filter { placements[$0]?.lane0 == lane } }
        guard let spot = RelativePosition.bestPlacement(mates.map { $0.map { offsets[$0] } }) else { return nil }
        switch spot {
            case .join(let i, let at):
                let slot = at < mates[i].count
                    ? placements[mates[i][at]]!.slot0
                    : mates[i].last.flatMap { placements[$0]?.slot1 }.map { $0 + 1 } ?? 0
                return .row(lane: used[i], slot: slot)
            case .newLane(let at):
                return .ownLane(at: at < used.count ? used[at] : (usedLanes.last ?? -1) + 1)
        }
    }

    enum RelativeSpot: Equatable {
        case row(lane: Int, slot: Int)
        case ownLane(at: Int)
    }

    /// Squeeze out empty cells: shift used lanes leftward so they're
    /// contiguous from index 0, and renumber slots within each lane to
    /// be contiguous from 0. `shape.lanes` stays put — trailing empties
    /// remain available for `appendLane()` and the rigid-grid feel is
    /// preserved. Slot and lane weights migrate with their indices.
    /// Single-lane spans only — multi-lane spans use `lane0`'s slot map.
    private func compactGaps() {
        let oldUsed = usedLanes
        if oldUsed.isEmpty {
            slotWeights.removeAll()
            return
        }
        // Lane renumber: shift leftward to fill gaps.
        var laneMap: [Int: Int] = [:]
        for (newL, oldL) in oldUsed.enumerated() { laneMap[oldL] = newL }
        let laneShift = oldUsed.enumerated().contains { $0.offset != $0.element }
        // Per-lane slot renumber maps + new weights.
        var slotMaps: [Int: [Int: Int]] = [:]
        var newSlotWeights: [Int: [CGFloat]] = [:]
        var slotShift = false
        for (newL, oldL) in oldUsed.enumerated() {
            var usedSlots = Set<Int>()
            for span in placements.values where span.lane0 <= oldL && oldL <= span.lane1 {
                for s in span.slot0 ... span.slot1 { usedSlots.insert(s) }
            }
            let sorted = usedSlots.sorted()
            var sm: [Int: Int] = [:]
            var weights: [CGFloat] = []
            for (newS, oldS) in sorted.enumerated() {
                sm[oldS] = newS
                if newS != oldS { slotShift = true }
                weights.append(slotWeight(lane: oldL, slot: oldS))
            }
            slotMaps[newL] = sm
            newSlotWeights[newL] = weights
        }
        guard laneShift || slotShift else { return } // already tight
        // Renumber placements.
        var newPlacements: [WindowId: TileSpan] = [:]
        for (wid, span) in placements {
            guard let nl0 = laneMap[span.lane0], let nl1 = laneMap[span.lane1],
                  let sm = slotMaps[nl0],
                  let ns0 = sm[span.slot0], let ns1 = sm[span.slot1]
            else { continue }
            newPlacements[wid] = TileSpan(lane0: nl0, lane1: nl1, slot0: ns0, slot1: ns1)
        }
        // Renumber lane weights — keep shape.lanes count, pad trailing with 1.0.
        if let oldLW = _laneWeights {
            var nlw: [CGFloat] = []
            for oldL in oldUsed {
                nlw.append(oldL < oldLW.count ? oldLW[oldL] : Self.defaultColumnWidth)
            }
            while nlw.count < shape.lanes { nlw.append(Self.defaultColumnWidth) }
            _laneWeights = nlw
        }
        placements = newPlacements
        slotWeights = newSlotWeights
        // shape.lanes UNCHANGED — trailing empties are part of the rigid grid.
    }

    func promote(_ windowId: WindowId) {
        guard placements[windowId] != nil else { return }
        zOrder.removeAll { $0 == windowId }
        zOrder.append(windowId)
    }

    /// Swap two columns wholesale: every placement currently in `laneA`
    /// moves to `laneB` (and vice-versa), `laneWeights` swap, and the
    /// per-lane slot weights swap so each column keeps its own row
    /// partition. Multi-lane spans that overlap exactly one of the
    /// swapped lanes pivot accordingly; spans that straddle both lanes
    /// are left unchanged (rare in the bloom model).
    func swapLanes(_ laneA: Int, _ laneB: Int) {
        guard laneA != laneB,
              0 <= laneA, laneA < shape.lanes,
              0 <= laneB, laneB < shape.lanes else { return }
        var newPlacements: [WindowId: TileSpan] = [:]
        for (wid, span) in placements {
            let nl0 = span.lane0 == laneA ? laneB : (span.lane0 == laneB ? laneA : span.lane0)
            let nl1 = span.lane1 == laneA ? laneB : (span.lane1 == laneB ? laneA : span.lane1)
            if nl0 <= nl1 {
                newPlacements[wid] = TileSpan(lane0: nl0, lane1: nl1, slot0: span.slot0, slot1: span.slot1)
            } else {
                newPlacements[wid] = span
            }
        }
        placements = newPlacements
        // Swap lane weights.
        var weights: [CGFloat] = []
        for l in 0 ..< shape.lanes { weights.append(laneWeight(lane: l)) }
        weights.swapAt(laneA, laneB)
        _laneWeights = weights
        // Swap per-lane slot weights so each column keeps its own row partition.
        let wA = slotWeights[laneA]
        let wB = slotWeights[laneB]
        slotWeights[laneA] = wB
        slotWeights[laneB] = wA
    }

    /// Append a brand new lane at the trailing edge, growing
    /// `shape.lanes` by 1. Returns the new lane's index. The new lane gets
    /// a default column width.
    func appendLane() -> Int {
        let newIdx = shape.lanes
        shape = LayoutShape(orientation: shape.orientation, lanes: shape.lanes + 1)
        fitLaneWeightsToShape()
        return newIdx
    }

    /// Keep the stored lane weights exactly `shape.lanes` long — padding
    /// with default columns, trimming dropped ones — whenever the shape
    /// changes. A shorter array once trapped `laneWeight` (index out of
    /// range) and crashed mur at startup; `laneWeight` tolerates it now,
    /// but `setLaneWeights` still rejects a mismatched count.
    private func fitLaneWeightsToShape() {
        guard var lw = _laneWeights else { return }
        if lw.count > shape.lanes { lw.removeLast(lw.count - shape.lanes) }
        while lw.count < shape.lanes { lw.append(Self.defaultColumnWidth) }
        _laneWeights = lw
    }

    /// Insert a new lane at index 0, shifting every existing placement,
    /// slot-weight key, and lane-weight entry one position to the right.
    func insertLaneAtFront() { insertLane(at: 0) }

    /// Insert a new lane at `idx`. Placements with `lane0 >= idx` shift
    /// right by 1; slot-weight keys and lane-weight entries shift to
    /// match. Used by `stacking-move` for the "extract between source and
    /// neighbour" step of the two-step inward move.
    func insertLane(at idx: Int) {
        guard idx >= 0, idx <= shape.lanes else { return }
        var newPlacements: [WindowId: TileSpan] = [:]
        for (wid, span) in placements {
            if span.lane0 >= idx {
                newPlacements[wid] = TileSpan(
                    lane0: span.lane0 + 1, lane1: span.lane1 + 1,
                    slot0: span.slot0, slot1: span.slot1,
                )
            } else {
                newPlacements[wid] = span
            }
        }
        placements = newPlacements
        var newSlotWeights: [Int: [CGFloat]] = [:]
        for (lane, w) in slotWeights {
            newSlotWeights[lane >= idx ? lane + 1 : lane] = w
        }
        slotWeights = newSlotWeights
        if var lw = _laneWeights, idx <= lw.count {
            lw.insert(Self.defaultColumnWidth, at: idx)
            _laneWeights = lw
        }
        shape = LayoutShape(orientation: shape.orientation, lanes: shape.lanes + 1)
    }

    /// Insert a new slot at index 0 within `lane`, shifting every
    /// placement that touches the lane down by 1 along the slot axis.
    func insertSlotAtFront(in lane: Int) { insertSlot(in: lane, at: 0) }

    /// Insert a new slot at `slotIdx` within `lane`. Placements in the
    /// lane at slots `>= slotIdx` shift down by 1; slot weights gain a
    /// new 1.0 entry at `slotIdx`. Used by `stacking-move` when merging a
    /// dragged-in window between existing rows of the target column.
    func insertSlot(in lane: Int, at slotIdx: Int) {
        guard 0 <= lane, lane < shape.lanes, slotIdx >= 0 else { return }
        var newPlacements: [WindowId: TileSpan] = [:]
        for (wid, span) in placements {
            if span.lane0 <= lane && lane <= span.lane1 && span.slot0 >= slotIdx {
                newPlacements[wid] = TileSpan(
                    lane0: span.lane0, lane1: span.lane1,
                    slot0: span.slot0 + 1, slot1: span.slot1 + 1,
                )
            } else {
                newPlacements[wid] = span
            }
        }
        placements = newPlacements
        var sw = slotWeights[lane] ?? []
        let cap = min(slotIdx, sw.count)
        sw.insert(1.0, at: cap)
        slotWeights[lane] = sw
    }

    /// Pick the slot index in `lane` that best matches a vertical (or
    /// horizontal in portrait) point. Used by `stacking-move` to decide
    /// above-vs-below when a window merges into a target column.
    /// Returns `0..<slotCount(in: lane)` for "insert before slot N",
    /// or `slotCount(in: lane)` for "append at the end".
    func insertionSlot(in lane: Int, at point: CGPoint, available: Rect, innerGap: CGFloat = 0) -> Int {
        let slots = slotCount(in: lane)
        if slots == 0 { return 0 }
        var weights: [CGFloat] = []
        for s in 0 ..< slots { weights.append(slotWeight(lane: lane, slot: s)) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return 0 }
        let landscape = shape.orientation == .landscape
        let pt = landscape ? point.y : point.x
        let start = landscape ? available.topLeftY : available.topLeftX
        let extent = landscape ? available.height : available.width
        let usable = extent - max(0, CGFloat(slots - 1)) * innerGap
        var c = start
        for s in 0 ..< slots {
            let w = weights[s] / total * usable
            if pt < c + w / 2 { return s }
            c += w + innerGap
        }
        return slots
    }

    /// Swap two rows within a single lane: every placement in `lane`
    /// touching `slotA` moves to `slotB` (and vice-versa), and the
    /// lane's slot weights swap so each row keeps its size.
    func swapSlots(in lane: Int, _ slotA: Int, _ slotB: Int) {
        guard slotA != slotB, 0 <= lane, lane < shape.lanes else { return }
        var newPlacements: [WindowId: TileSpan] = [:]
        for (wid, span) in placements {
            if span.lane0 <= lane && lane <= span.lane1 {
                let ns0 = span.slot0 == slotA ? slotB : (span.slot0 == slotB ? slotA : span.slot0)
                let ns1 = span.slot1 == slotA ? slotB : (span.slot1 == slotB ? slotA : span.slot1)
                if ns0 <= ns1 {
                    newPlacements[wid] = TileSpan(lane0: span.lane0, lane1: span.lane1, slot0: ns0, slot1: ns1)
                } else {
                    newPlacements[wid] = span
                }
            } else {
                newPlacements[wid] = span
            }
        }
        placements = newPlacements
        // Swap slot weights for this lane.
        var sw = slotWeights[lane] ?? []
        let needed = max(slotA, slotB) + 1
        while sw.count < needed { sw.append(1.0) }
        sw.swapAt(slotA, slotB)
        slotWeights[lane] = sw
    }

    /// Switch shape (e.g. monitor rotated, or user changed lane count).
    /// Returns evicted windows (those whose lane range no longer fits).
    func reshape(to newShape: LayoutShape) -> [WindowId] {
        if newShape == shape { return [] }
        var evicted: [WindowId] = []
        var rebuilt: [WindowId: TileSpan] = [:]
        for (wid, span) in placements {
            if span.lane1 < newShape.lanes {
                rebuilt[wid] = span
            } else {
                evicted.append(wid)
            }
        }
        var rebuiltWeights: [Int: [CGFloat]] = [:]
        for (lane, w) in slotWeights where lane < newShape.lanes { rebuiltWeights[lane] = w }
        shape = newShape
        fitLaneWeightsToShape()
        placements = rebuilt
        slotWeights = rebuiltWeights
        zOrder.removeAll { evicted.contains($0) }
        return evicted
    }

    // MARK: Queries

    /// Lanes containing at least one window. Sorted ascending. A multi-lane
    /// span contributes every lane it covers.
    var usedLanes: [Int] {
        var s: Set<Int> = []
        for span in placements.values {
            for lane in span.lane0 ... span.lane1 { s.insert(lane) }
        }
        return s.sorted()
    }

    /// Lanes with no windows.
    var emptyLanes: [Int] {
        let used = Set(usedLanes)
        return (0 ..< shape.lanes).filter { !used.contains($0) }
    }

    /// Number of slots in a lane = `max(slot1) + 1` over placements that
    /// touch this lane (single- or multi-lane).
    func slotCount(in lane: Int) -> Int {
        var maxSlot = -1
        for span in placements.values where span.lane0 <= lane && lane <= span.lane1 {
            if span.slot1 > maxSlot { maxSlot = span.slot1 }
        }
        return maxSlot + 1
    }

    func windows(in lane: Int) -> [WindowId] {
        placements
            .filter { $0.value.lane0 <= lane && lane <= $0.value.lane1 }
            .sorted { $0.value.slot0 < $1.value.slot0 }
            .map(\.key)
    }

    // MARK: Lane weights

    /// Per-lane weight along the LANE axis (column widths in landscape,
    /// row heights in portrait). Default 1.0 each — equal partition.
    /// Mutated by mouse-resize on the lane-axis edges (left/right in
    /// landscape, top/bottom in portrait), AeroSpace-style.
    /// Stored separately from `slotWeights` because slots are per-lane;
    /// these weights are workspace-level.
    private var _laneWeights: [CGFloat]?

    /// mur — the smallest size each window has been seen to accept, in
    /// points (an app like Spotify refuses to go narrower than ~800px), and
    /// the largest it has been seen to take: handed a taller row, it stayed
    /// shorter. Learned from the post-layout fill check. The lane-axis
    /// component of a minimum is what `laneExtents` honours, the slot-axis
    /// one of both what `slotExtents` does. Kept per window, not per
    /// workspace (`WindowSizeLimits`): a moved window keeps them.
    let sizeLimits: WindowSizeLimits
    var minimumSizes: [WindowId: CGSize] { sizeLimits.minimumSizes }
    var maximumSizes: [WindowId: CGSize] { sizeLimits.maximumSizes }

    func raiseMinimumSize(_ windowId: WindowId, to size: CGSize) {
        sizeLimits.raiseMinimumSize(windowId, to: size)
    }

    func lowerMaximumSize(_ windowId: WindowId, to size: CGSize) {
        sizeLimits.lowerMaximumSize(windowId, to: size)
    }

    func laneWeight(lane: Int) -> CGFloat {
        guard lane >= 0, lane < shape.lanes else { return Self.defaultColumnWidth }
        // The stored array can be shorter than `shape.lanes` (shape changed
        // after the weights were set); a missing entry is a default column.
        guard let weights = _laneWeights, lane < weights.count else { return Self.defaultColumnWidth }
        return weights[lane]
    }

    /// mur — the narrowest any window renders, in points
    /// (`minimum-window-width`, set from the config by every layout pass):
    /// a column in landscape, a slot of a row in portrait. Only as far as
    /// the screen allows: n columns never get more than `usable / n` each
    /// from it, so it never pushes a column off screen. A window's own
    /// minimum (`minimumSizes`) still wins when it is higher, and is never
    /// cut down.
    var minimumWindowWidth: CGFloat = 0

    /// The other columns' shares while one column is being resized
    /// (`StackingResize.sharesOfOthers`).
    var laneResizeShares: StackingResize.LaneResizeShares?

    func setLaneWeights(_ weights: [CGFloat]) {
        guard weights.count == shape.lanes, weights.allSatisfy({ $0 > 0 }) else { return }
        _laneWeights = weights
    }

    /// Size `lane` to exactly `fraction` of the lane axis among the
    /// currently used lanes — column width in landscape, row height in
    /// portrait (the axes invert with orientation). The other used lanes
    /// keep their relative proportions and share the remaining
    /// `1 - fraction`. No-op unless `0 < fraction < 1` and there are ≥2
    /// used lanes (a lone lane fills the axis regardless of weight, since
    /// empty lanes collapse). Used to open a terminal at a fixed width.
    func setLaneFraction(_ fraction: CGFloat, lane: Int) {
        guard fraction > 0, fraction < 1 else { return }
        let used = usedLanes
        guard used.contains(lane), used.count >= 2 else { return }
        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        let others = used.filter { $0 != lane }
        let othersSum = others.reduce(0.0) { $0 + weights[$1] }
        guard othersSum > 0 else { return }
        weights[lane] = fraction
        let scale = (1 - fraction) / othersSum
        for l in others { weights[l] = weights[l] * scale }
        setLaneWeights(weights)
    }

    /// Set `lane`'s absolute desired width as a fraction of the lane-axis
    /// extent (column width in landscape / row height in portrait), leaving
    /// the other lanes' weights untouched. Combined with fit-or-center in
    /// `resolveRect`: a used-lane total below 1 renders CENTERED with slack;
    /// at or above 1 the columns shrink to fill. Used to open a terminal at
    /// a fixed 1/3 (or 1/5) width that centers when it's the only column.
    func setLaneAbsoluteWidth(_ fraction: CGFloat, lane: Int) {
        guard fraction > 0, lane >= 0, lane < shape.lanes else { return }
        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        weights[lane] = fraction
        setLaneWeights(weights)
    }

    /// mur — the absolute width a column OPENING beside `existing` (the
    /// widths of the columns already there) should get.
    ///
    /// A narrow strip keeps fit-or-center: the newcomer takes its `natural`
    /// width and the group re-centres. But once the existing columns FILL
    /// the axis (total ≥ 1 — e.g. a lone column after a close), a natural
    /// 1/3 would render that full-width column at 75% and the newcomer at
    /// 25%. Instead the newcomer gets the existing columns' average width,
    /// so it renders at an equal `1/(n+1)` share and the others shrink
    /// proportionally: one full-width terminal + a new one → 50/50.
    static func widthForNewColumn(natural: CGFloat, existing: [CGFloat]) -> CGFloat {
        let total = existing.reduce(0, +)
        guard !existing.isEmpty, total >= fillThreshold - 1e-6 else { return natural }
        return total / CGFloat(existing.count)
    }

    /// mur — A STRIP USING 75% OF THE SCREEN FILLS IT. Below this share of
    /// the lane axis the used columns render at their own widths, centred
    /// (fit-or-center); at or above it they scale up to cover the axis edge
    /// to edge, so a nearly-full strip doesn't leave two thin margins. It
    /// is decided at render time from the stored weights, which aren't
    /// touched: close or narrow a column and the strip centres again.
    static let fillThreshold: CGFloat = 0.75

    /// What the used columns' weights are divided by to give the fraction of
    /// the lane axis each renders at: `total` once it reaches
    /// `fillThreshold` (fill, or shrink to fit), else 1 (natural widths).
    static func renderedTotal(_ total: CGFloat) -> CGFloat {
        total >= fillThreshold - 1e-9 ? total : 1
    }

    // MARK: Moved windows keep their size

    /// mur — A MOVED WINDOW KEEPS ITS WIDTH. Give `lane` the absolute width
    /// `width` (a fraction of the lane axis: column width in landscape, row
    /// height in portrait) and shrink the other columns in proportion to
    /// their widths, only as far as needed to make room: a strip that still
    /// fits stays centred and keeps its widths. Every column keeps at least
    /// `StackingResize.minLaneWidth`, so a very wide window gives way a
    /// little rather than squeezing its neighbours to nothing. A lone column
    /// just takes the width and is centred.
    /// mur — A COLUMN EMPTIED BY A MOVE HANDS ITS ROOM TO THE OTHERS, as a
    /// closing one does (`redistributeWidthOfClosingLanes`): a lone window
    /// moved into the next column as a row left its column's room empty, or
    /// the strip re-centred narrower. When the strip filled the screen
    /// before the move (`usedTotalBefore` at least `fillThreshold`), the
    /// columns left scale in proportion to fill it again; with no column
    /// emptied, only if the move left the strip narrower than the
    /// threshold (a full strip stays full). A narrower strip stays
    /// centred. Call after the whole move, the halfway width
    /// (`meetHalfway`) included.
    func fillAfterMove(usedLanesBefore: Int, usedTotalBefore: CGFloat) {
        let used = usedLanes
        guard !used.isEmpty, usedTotalBefore >= Self.fillThreshold - 1e-9 else { return }
        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        let total = used.reduce(0.0) { $0 + weights[$1] }
        guard total > 0, used.count < usedLanesBefore || total < Self.fillThreshold - 1e-9 else { return }
        for l in used { weights[l] /= total }
        setLaneWeights(weights)
    }

    /// The used lanes' summed weight.
    var usedLaneTotal: CGFloat { usedLanes.reduce(0.0) { $0 + laneWeight(lane: $1) } }

    func keepLaneWidth(_ width: CGFloat, lane: Int) {
        let used = usedLanes
        guard used.contains(lane), width > 0 else { return }
        let minW = StackingResize.minLaneWidth
        let others = used.filter { $0 != lane }
        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        let w = max(minW, min(width, 1 - CGFloat(others.count) * minW))
        let othersTotal = others.reduce(0.0) { $0 + weights[$1] }
        if othersTotal > 1 - w, othersTotal > 0 {
            for l in others { weights[l] = max(minW, weights[l] * (1 - w) / othersTotal) }
        }
        weights[lane] = w
        setLaneWeights(weights)
    }

    /// mur — gives the row at `slot` `share` of its column (row height in
    /// landscape, width in portrait). The other rows keep their proportions
    /// and take the rest, each at least the `1/16` floor of
    /// `normalizeWeights`. A window moved into another column gets
    /// `halfwayRowShare` of it.
    func keepSlotShare(_ share: CGFloat, lane: Int, slot: Int) {
        let n = slotCount(in: lane)
        guard n >= 2, slot >= 0, slot < n, share > 0 else { return }
        let f = min(max(share, 1.0 / 16), 1 - CGFloat(n - 1) / 16)
        var weights: [CGFloat] = (0 ..< n).map { slotWeight(lane: lane, slot: $0) }
        let othersTotal = weights.reduce(0, +) - weights[slot]
        guard othersTotal > 0 else { return }
        weights[slot] = f * othersTotal / (1 - f)
        setSlotWeights(lane: lane, weights: weights)
    }

    /// Put `windowId` (not yet in this grid) in a column of its own,
    /// inserted before lane `lane` (`usedLanes.count`, or past the last
    /// used lane, appends), at `width` — see `keepLaneWidth`.
    func placeInOwnLane(_ windowId: WindowId, at lane: Int, width: CGFloat) {
        let idx = max(0, lane)
        let target: Int
        if idx >= shape.lanes {
            target = appendLane()
        } else {
            if usedLanes.contains(idx) { insertLane(at: idx) }
            target = idx
        }
        place(windowId, at: .soleSlot(lane: target))
        if let placed = placements[windowId] { keepLaneWidth(width, lane: placed.lane0) }
    }

    /// The lane a column entering at `point` is inserted before: the first
    /// used lane whose centre lies past the point along the lane axis, or
    /// one past the last used lane. Mirrors `resolveRect`'s geometry.
    func laneInsertionIndex(at point: CGPoint, in available: Rect, innerGap: CGFloat = 0) -> Int {
        let used = usedLanes
        guard !used.isEmpty else { return 0 }
        let landscape = shape.orientation == .landscape
        let axisFull = landscape ? available.width : available.height
        var c = (landscape ? available.topLeftX : available.topLeftY)
        let pt = landscape ? point.x : point.y
        let (offset, extents) = laneExtents(used: used, laneAxisFull: axisFull, innerGap: innerGap)
        c += offset
        for (i, l) in used.enumerated() {
            if pt < c + extents[i] / 2 { return l }
            c += extents[i] + innerGap
        }
        return (used.last ?? -1) + 1
    }

    // MARK: Slot weights

    func slotWeight(lane: Int, slot: Int) -> CGFloat {
        let w = slotWeights[lane] ?? []
        return slot >= 0 && slot < w.count ? w[slot] : 1.0
    }

    func setSlotWeights(lane: Int, weights: [CGFloat]) {
        guard lane >= 0 && lane < shape.lanes, weights.allSatisfy({ $0 > 0 }) else { return }
        slotWeights[lane] = weights
    }

    private func ensureSlotWeightsCapacity(lane: Int, upTo slot: Int) {
        var w = slotWeights[lane] ?? []
        while w.count <= slot { w.append(1.0) }
        slotWeights[lane] = w
    }

    private func compactLaneIfNeeded(_ lane: Int) {
        let needed = slotCount(in: lane)
        if needed == 0 {
            slotWeights.removeValue(forKey: lane)
        } else if var w = slotWeights[lane], w.count > needed {
            w.removeLast(w.count - needed)
            slotWeights[lane] = w
        }
    }
}

// MARK: - Geometry (orientation-aware)

extension StackingLayout {
    /// Resolve a window's screen-space rect. `available` is post-outer-gap
    /// workspace rect; `innerGap` separates adjacent USED lanes and
    /// adjacent slots within a lane.
    ///
    /// Empty lanes collapse: only `usedLanes` are rendered. Used lanes
    /// are partitioned by per-lane weights (default 1.0 = equal). The
    /// AeroSpace-style mouse-resize on lane-axis edges mutates these
    /// per-lane weights via `setLaneWeights`.
    func resolveRect(
        for windowId: WindowId,
        in available: Rect,
        innerGap: CGFloat = 0,
    ) -> Rect? {
        guard let span = placements[windowId] else { return nil }
        let used = usedLanes
        guard !used.isEmpty else { return nil }
        // A multi-lane span is anchored to its low/high lane in the visible
        // partition. Both must be in `used` (they are by definition — they
        // contain this very window).
        guard let visIdx0 = used.firstIndex(of: span.lane0),
              let visIdx1 = used.firstIndex(of: span.lane1) else { return nil }

        // Lane axis: weighted partition over USED lanes only.
        guard used.map({ laneWeight(lane: $0) }).reduce(0, +) > 0 else { return nil }

        // Slot axis: weighted partition of `lane0` (canonical for multi-lane
        // spans). All covered lanes are grown to at least `slot1+1` slots
        // by `place(...)`, so `lane0`'s weights are well-defined.
        let slots = slotCount(in: span.lane0)
        guard slots > 0, span.slot0 < slots, span.slot1 < slots else { return nil }
        guard (0 ..< slots).map({ slotWeight(lane: span.lane0, slot: $0) }).reduce(0, +) > 0 else { return nil }
        let totalSlotGap = max(0, CGFloat(slots - 1)) * innerGap

        let landscape = shape.orientation == .landscape
        let slotAxisFull = landscape ? available.height : available.width
        let rows = slotExtents(lane: span.lane0, usable: slotAxisFull - totalSlotGap)
        let slotStart = rows[..<span.slot0].reduce(0, +) + CGFloat(span.slot0) * innerGap
        let slotSpan = rows[span.slot0 ... span.slot1].reduce(0, +) + CGFloat(span.slot1 - span.slot0) * innerGap
        let laneAxisFull = landscape ? available.width : available.height
        let (laneCenterOffset, extents) = laneExtents(used: used, laneAxisFull: laneAxisFull, innerGap: innerGap)
        var lanePrefix: CGFloat = 0
        for i in 0 ..< visIdx0 { lanePrefix += extents[i] }
        var laneExtent: CGFloat = 0
        for i in visIdx0 ... visIdx1 { laneExtent += extents[i] }
        let laneStartLow = laneCenterOffset + lanePrefix + CGFloat(visIdx0) * innerGap
        let laneSpan = laneExtent + CGFloat(visIdx1 - visIdx0) * innerGap

        switch shape.orientation {
            case .landscape:
                // Lane axis = X (fit-or-center), slot axis = Y (fills column).
                // Never emit a negative size (e.g. gaps wider than the axis).
                return Rect(
                    topLeftX: available.topLeftX + laneStartLow, topLeftY: available.topLeftY + slotStart,
                    width: max(0, laneSpan), height: max(0, slotSpan),
                )
            case .portrait:
                // Lane axis = Y (fit-or-center), slot axis = X (fills row).
                return Rect(
                    topLeftX: available.topLeftX + slotStart, topLeftY: available.topLeftY + laneStartLow,
                    width: max(0, slotSpan), height: max(0, laneSpan),
                )
        }
    }

    /// The rendered lane-axis extent (points, gaps excluded) of each used
    /// lane, and the offset of the first one. Shared by `resolveRect` and
    /// `cellAt` so hit testing matches what's on screen.
    ///
    /// mur — fit-or-center (naru-style, carousel disabled). Lane weights are
    /// absolute fractions of the lane-axis extent. If the used columns'
    /// desired total is below `fillThreshold` (0.75) the strip renders at
    /// those widths and is CENTERED; from there on the columns scale by a
    /// shared factor to FILL the axis — up when the total is under 1, down
    /// when it's over (`renderedTotal`).
    ///
    /// mur — MINIMUM SIZES WIN. A column holding a window that can't go
    /// narrower (`minimumSizes`) is widened to that minimum, and the room
    /// comes first from empty screen (a centred strip just gets wider), then
    /// out of the other columns in proportion to their widths — never below
    /// their own minimums. Without this the window overflows its cell
    /// and runs off the screen edge or under its neighbour. If the minimums
    /// alone exceed the screen there is nothing left to give; they overflow.
    /// The width `minimumWindowWidth` gives each of `count` windows side by
    /// side in `usable` points.
    func sharedMinimumWidth(count: Int, usable: CGFloat) -> CGFloat {
        count > 0 ? max(0, min(minimumWindowWidth, usable / CGFloat(count))) : 0
    }

    /// The narrowest each of `used` may render, in points along the lane
    /// axis (`usable` of it without gaps): the widest minimum
    /// (`minimumSizes`) of its single-lane windows, and in landscape at
    /// least `minimumWindowWidth`.
    func laneMinimums(used: [Int], usable: CGFloat) -> [CGFloat] {
        let landscape = shape.orientation == .landscape
        let floor = landscape ? sharedMinimumWidth(count: used.count, usable: usable) : 0
        return used.map { lane in
            windows(in: lane).reduce(floor) { acc, id in
                guard let span = placements[id], span.lane0 == span.lane1, let size = minimumSizes[id] else { return acc }
                return max(acc, landscape ? size.width : size.height)
            }
        }
    }

    func laneExtents(used: [Int], laneAxisFull: CGFloat, innerGap: CGFloat) -> (offset: CGFloat, extents: [CGFloat]) {
        let totalLaneGap = max(0, CGFloat(used.count - 1)) * innerGap
        let usable = laneAxisFull - totalLaneGap
        let weights = used.map { laneWeight(lane: $0) }
        let scale = usable / Self.renderedTotal(weights.reduce(0, +))
        let base = weights.map { $0 * scale }
        let mins = laneMinimums(used: used, usable: usable)
        // Pin each lane whose share would fall below its minimum, then
        // re-share what's left among the rest, until nothing new is pinned.
        var pinned = Set<Int>()
        var extents = base
        while true {
            let pinnedTotal = pinned.reduce(CGFloat(0)) { $0 + mins[$1] }
            let freeBase = base.indices.filter { !pinned.contains($0) }.reduce(CGFloat(0)) { $0 + base[$1] }
            let room = usable - pinnedTotal
            let k = freeBase > 0 ? min(1, max(0, room) / freeBase) : 1
            let newlyPinned = base.indices.filter { !pinned.contains($0) && base[$0] * k < mins[$0] }
            for i in base.indices { extents[i] = pinned.contains(i) ? mins[i] : base[i] * k }
            if newlyPinned.isEmpty { break }
            pinned.formUnion(newlyPinned)
        }
        let content = extents.reduce(0, +) + totalLaneGap
        return (max(0, (laneAxisFull - content) / 2), extents)
    }

    /// The rendered slot-axis extent (points, gaps excluded) of each slot in
    /// `lane`: row heights in landscape, widths in portrait. Shared by
    /// `resolveRect` and `cellAt`.
    ///
    /// mur — THE ROWS FILL THE COLUMN. Slots share `usable` by weight, but
    /// a window that can't be shorter than its share (`minimumSizes`) or
    /// can't be taller (`maximumSizes`) is pinned at that size, and the
    /// rows around it take up the difference. Otherwise it overflows onto
    /// the row below, or stops short and leaves a gap nobody fills. Only
    /// when every row is pinned short is there nothing left to fill with.
    func slotExtents(lane: Int, usable: CGFloat) -> [CGFloat] {
        let slots = slotCount(in: lane)
        let weights = (0 ..< slots).map { slotWeight(lane: lane, slot: $0) }
        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0, usable > 0 else { return weights.map { _ in 0 } }
        let base = weights.map { $0 / totalWeight * usable }
        // A lone row is the whole column whatever its window's limits.
        guard slots > 1 else { return base }
        let landscape = shape.orientation == .landscape
        let floor = landscape ? 0 : sharedMinimumWidth(count: slots, usable: usable)
        var lo = [CGFloat](repeating: floor, count: slots)
        var hi = [CGFloat](repeating: .infinity, count: slots)
        for (id, span) in placements where span.lane0 == lane && span.lane1 == lane && span.slot0 == span.slot1 {
            if let size = minimumSizes[id] { lo[span.slot0] = max(lo[span.slot0], min(usable, landscape ? size.height : size.width)) }
            if let size = maximumSizes[id] { hi[span.slot0] = min(hi[span.slot0], landscape ? size.height : size.width) }
        }
        for i in 0 ..< slots { hi[i] = max(hi[i], lo[i]) }
        // Pin each row its share would push past a limit, then re-share
        // what's left among the rest, until nothing new is pinned.
        var pinned: [Int: CGFloat] = [:]
        var extents = base
        while true {
            let free = base.indices.filter { pinned[$0] == nil }
            let room = max(0, usable - pinned.values.reduce(0, +))
            let freeBase = free.reduce(CGFloat(0)) { $0 + base[$1] }
            for i in free { extents[i] = freeBase > 0 ? base[i] / freeBase * room : 0 }
            for (i, v) in pinned { extents[i] = v }
            let newlyPinned = free.filter { extents[$0] < lo[$0] || extents[$0] > hi[$0] }
            if newlyPinned.isEmpty { break }
            for i in newlyPinned { pinned[i] = extents[i] < lo[i] ? lo[i] : hi[i] }
        }
        return extents
    }
}

// MARK: - Hit testing

extension StackingLayout {
    /// Find the (lane, slot) cell containing `point`, given the
    /// workspace's available rect. Used for drag-and-drop snap.
    /// Returns nil when the grid is empty.
    func cellAt(point: CGPoint, in available: Rect, innerGap: CGFloat = 0) -> (lane: Int, slot: Int)? {
        let used = usedLanes
        guard !used.isEmpty else { return nil }
        let totalLaneGap = max(0, CGFloat(used.count - 1)) * innerGap
        let usedLW = used.map { laneWeight(lane: $0) }
        let totalLW = usedLW.reduce(0, +)
        guard totalLW > 0 else { return nil }

        let mainPt: CGFloat, secPt: CGFloat
        let mainStart: CGFloat, secStart: CGFloat
        let usableMain: CGFloat, usableSecAxis: CGFloat
        switch shape.orientation {
            case .landscape:
                mainPt = point.x; secPt = point.y
                mainStart = available.topLeftX; secStart = available.topLeftY
                usableMain = available.width - totalLaneGap
                usableSecAxis = available.height
            case .portrait:
                mainPt = point.y; secPt = point.x
                mainStart = available.topLeftY; secStart = available.topLeftX
                usableMain = available.height - totalLaneGap
                usableSecAxis = available.width
        }
        // Walk lane partition (mirrors resolveRect).
        let (laneCenterOffset, extents) = laneExtents(used: used, laneAxisFull: usableMain + totalLaneGap, innerGap: innerGap)
        var c = mainStart + laneCenterOffset
        var lane = used.last ?? 0
        for (i, l) in used.enumerated() {
            let w = extents[i]
            if mainPt < c + w { lane = l; break }
            c += w + innerGap
        }
        // Walk slot partition within that lane (mirrors resolveRect).
        let slots = slotCount(in: lane)
        guard slots > 0 else { return (lane, 0) }
        let totalSlotGap = max(0, CGFloat(slots - 1)) * innerGap
        let rows = slotExtents(lane: lane, usable: usableSecAxis - totalSlotGap)
        var c2 = secStart
        var slot = slots - 1
        for s in 0 ..< slots {
            let w = rows[s]
            if secPt < c2 + w { slot = s; break }
            c2 += w + innerGap
        }
        return (lane, slot)
    }
}

// MARK: - Placement heuristic

extension StackingLayout {
    /// Decide where a new window goes:
    ///   - empty workspace → lane 0, slot 0.
    ///   - exactly one used lane → split into a fresh lane (a new column
    ///     in landscape, a new row in portrait) so we move from a single-
    ///     stack layout into a side-by-side one.
    ///   - 2+ used lanes → stack as a new bottom row in the focused
    ///     window's column. If there's no focused tiled window, stack in
    ///     the rightmost used lane.
    /// Beyond the single-lane case, new columns stay user-driven
    /// (`stacking-place`, drag-and-drop, or the extend-on-edge gesture).
    func placementForNewWindow(focusedLane: Int? = nil) -> TileSpan {
        let used = usedLanes
        if used.isEmpty { return .soleSlot(lane: 0) }
        if used.count == 1 {
            let onlyUsed = used[0]
            let nextEmpty = onlyUsed + 1 < shape.lanes
                ? onlyUsed + 1
                : appendLane()
            return .soleSlot(lane: nextEmpty)
        }
        let targetLane = focusedLane ?? used.last!
        let newSlot = slotCount(in: targetLane)
        return .single(lane: targetLane, slot: newSlot)
    }
}
