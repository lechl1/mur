import AppKit
import Common

/// mur — A WINDOW WHOSE MINIMUM DOESN'T FIT MOVES, OR FLOATS.
///
/// The minimums the fill check learns (`minimumSizes`, and
/// `minimumWindowWidth` under them) win over the cell a window is given. When
/// the rows of one column can't all be as tall as their windows' minimums
/// (wide in portrait), or the columns can't all be as wide as theirs (tall in
/// portrait), they run off the screen or over each other. So a layout pass
/// first moves one of those windows somewhere they all fit:
///  - out of its column into a column of its own beside it (a row below in
///    portrait), when it shared the column;
///  - else as the last row of another column (a column to the side in
///    portrait), the nearest first;
///  - else it floats, at 80% of the screen, no bigger than its maximum, no
///    smaller than its minimum, centred (`overflowFloatFrame`).
///
/// The window moved is the most recently placed or focused of those involved
/// (`zOrder`): the one that just joined. A move is taken only when the whole
/// workspace fits after it; one that doesn't is never made, so nothing
/// ping-pongs between columns.
extension StackingLayout {
    enum OverflowFix: Equatable {
        /// A column of its own, after the column holding `besideOf`.
        case ownLane(besideOf: WindowId)
        /// The last row of the column holding `joining`.
        case joinLane(joining: WindowId)
        case float
    }

    struct OverflowMove: Equatable {
        let windowId: WindowId
        let fix: OverflowFix
    }

    /// The used lanes' windows, in lane order, each lane in slot order.
    private var laneGroups: [[WindowId]] { usedLanes.map { windows(in: $0) } }

    /// How far the minimums of `groups` overflow the screen, in points along
    /// both axes summed (0: everything fits). Mirrors `laneMinimums` and
    /// `slotExtents`: only single-cell windows have minimums, and a lone row
    /// is the whole column whatever its window's minimum.
    func minimumOverflow(_ groups: [[WindowId]], laneAxis: CGFloat, slotAxis: CGFloat, innerGap: CGFloat) -> CGFloat {
        let groups = groups.filter { !$0.isEmpty }
        guard !groups.isEmpty else { return 0 }
        let landscape = shape.orientation == .landscape
        func minimum(_ id: WindowId, laneAxis isLane: Bool) -> CGFloat {
            guard let size = minimumSizes[id] else { return 0 }
            return isLane == landscape ? size.width : size.height
        }
        let laneUsable = laneAxis - CGFloat(groups.count - 1) * innerGap
        let laneFloor = landscape ? sharedMinimumWidth(count: groups.count, usable: laneUsable) : 0
        let laneTotal = groups.reduce(CGFloat(0)) { acc, group in
            acc + group.reduce(laneFloor) { max($0, isSingleCell($1) ? minimum($1, laneAxis: true) : 0) }
        }
        var overflow = max(0, laneTotal - laneUsable)
        for group in groups where group.count > 1 {
            let slotUsable = slotAxis - CGFloat(group.count - 1) * innerGap
            let slotFloor = landscape ? 0 : sharedMinimumWidth(count: group.count, usable: slotUsable)
            let slotTotal = group.reduce(CGFloat(0)) { acc, id in
                acc + max(slotFloor, isSingleCell(id) ? min(slotUsable, minimum(id, laneAxis: false)) : 0)
            }
            overflow += max(0, slotTotal - slotUsable)
        }
        return overflow
    }

    private func isSingleCell(_ id: WindowId) -> Bool {
        placements[id].map { $0.lane0 == $0.lane1 && $0.slot0 == $0.slot1 } ?? false
    }

    /// Half a point of rounding is not an overflow.
    private static let overflowTolerance: CGFloat = 0.5

    /// The move that makes the workspace's minimums fit, if they don't.
    func overflowMove(laneAxis: CGFloat, slotAxis: CGFloat, innerGap: CGFloat) -> OverflowMove? {
        let groups = laneGroups
        func overflow(_ g: [[WindowId]]) -> CGFloat { minimumOverflow(g, laneAxis: laneAxis, slotAxis: slotAxis, innerGap: innerGap) }
        let total = overflow(groups)
        guard total > Self.overflowTolerance else { return nil }
        let lanesOverflow = overflow(groups.map { [$0[0]] }) > Self.overflowTolerance
        // The windows whose minimums take part, most recently placed first.
        let crowded = Set(groups.indices.filter { overflow([groups[$0]]) > Self.overflowTolerance }.flatMap { groups[$0] })
        let involved = zOrder.reversed().filter { isSingleCell($0) && (lanesOverflow || crowded.contains($0)) }
        guard !involved.isEmpty else { return nil }
        func without(_ id: WindowId) -> (groups: [[WindowId]], from: Int) {
            let from = groups.firstIndex { $0.contains(id) } ?? 0
            return (groups.map { $0.filter { $0 != id } }, from)
        }
        for id in involved {
            let (rest, from) = without(id)
            if groups[from].count > 1 {
                var g = rest
                g.insert([id], at: from + 1)
                if overflow(g) <= Self.overflowTolerance, let beside = rest[from].first {
                    return OverflowMove(windowId: id, fix: .ownLane(besideOf: beside))
                }
            }
            // The nearest column first, the next one before the previous.
            let targets = rest.indices.filter { $0 != from && !rest[$0].isEmpty }
                .sorted { (abs($0 - from), $0 < from ? 1 : 0) < (abs($1 - from), $1 < from ? 1 : 0) }
            for t in targets {
                var g = rest
                g[t].append(id)
                if overflow(g) <= Self.overflowTolerance, let joining = rest[t].first {
                    return OverflowMove(windowId: id, fix: .joinLane(joining: joining))
                }
            }
        }
        // Nowhere fits: float the most recent window whose leaving makes the
        // rest fit, else the one with the largest minimum (the most room).
        if let id = involved.first(where: { overflow(without($0).groups) <= Self.overflowTolerance }) {
            return OverflowMove(windowId: id, fix: .float)
        }
        let largest = involved.max { area(minimumSizes[$0]) < area(minimumSizes[$1]) } ?? involved[0]
        return OverflowMove(windowId: largest, fix: .float)
    }

    private func area(_ size: CGSize?) -> CGFloat { size.map { $0.width * $0.height } ?? 0 }

    /// Carry out `move`. A float only leaves the grid here; the caller floats
    /// the window (`Workspace.fixOverflowingMinimums`).
    func apply(_ move: OverflowMove) {
        let id = move.windowId
        switch move.fix {
            case .ownLane(let beside):
                remove(id)
                guard let lane = placements[beside]?.lane0 else { return }
                let width = Self.widthForNewColumn(natural: Self.defaultColumnWidth, existing: usedLanes.map { laneWeight(lane: $0) })
                placeInOwnLane(id, at: lane + 1, width: width)
            case .joinLane(let joining):
                remove(id)
                guard let lane = placements[joining]?.lane0 else { return }
                place(id, at: .single(lane: lane, slot: slotCount(in: lane)))
            case .float:
                remove(id)
        }
    }
}

/// Where a window that fits nowhere floats: 80% of `visible` on each axis,
/// no bigger than its `maximum`, no smaller than its `minimum`, never bigger
/// than `visible`, centred.
func overflowFloatFrame(minimum: CGSize?, maximum: CGSize?, in visible: Rect) -> Rect {
    func side(_ full: CGFloat, _ lo: CGFloat?, _ hi: CGFloat?) -> CGFloat {
        min(full, max(lo ?? 0, min(hi ?? .infinity, full * 0.8)))
    }
    let w = side(visible.width, minimum?.width, maximum?.width)
    let h = side(visible.height, minimum?.height, maximum?.height)
    return Rect(topLeftX: visible.topLeftX + (visible.width - w) / 2, topLeftY: visible.topLeftY + (visible.height - h) / 2, width: w, height: h)
}

extension Workspace {
    /// Move or float the windows whose minimums don't fit the screen
    /// (`StackingLayout.overflowMove`). Floated windows are recorded as
    /// explicit floats: the grid stays out of their way until the user tiles
    /// them again (`layout tiling`).
    @MainActor
    func fixOverflowingMinimums(in rect: Rect, innerGap: CGFloat) {
        let layout = stackingLayout
        let landscape = layout.shape.orientation == .landscape
        let laneAxis = landscape ? rect.width : rect.height
        let slotAxis = landscape ? rect.height : rect.width
        for _ in 0 ..< layout.placements.count {
            guard let move = layout.overflowMove(laneAxis: laneAxis, slotAxis: slotAxis, innerGap: innerGap) else { return }
            layout.apply(move)
            let id = move.windowId
            switch move.fix {
                case .ownLane:
                    eprint("mur: window \(id) can't fit its minimum beside its column mates; it takes a \(landscape ? "column" : "row") of its own")
                case .joinLane:
                    eprint("mur: window \(id) can't fit its minimum; it joins another \(landscape ? "column" : "row")")
                case .float:
                    eprint("mur: window \(id) can't fit its minimum anywhere on \(name); it floats")
                    guard let window = Window.get(byId: id) else { continue }
                    explicitlyFloatingWindowIds.insert(id)
                    window.bindAsFloatingWindow(to: self)
                    let frame = overflowFloatFrame(
                        minimum: layout.minimumSizes[id], maximum: layout.maximumSizes[id],
                        in: workspaceMonitor.visibleRect,
                    )
                    window.setAxFrame(frame.topLeftCorner, frame.size)
            }
        }
    }
}
