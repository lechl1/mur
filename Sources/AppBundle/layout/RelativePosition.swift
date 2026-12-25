import Foundation

/// mur — WHERE ANOTHER WINDOW WAS, SEEN FROM THIS ONE.
///
/// `lanes` counts columns to the right (landscape) or rows down (portrait):
/// +2 is two columns right, -1 the column on the left, 0 the same column.
/// `slots` counts rows down within that column (columns right in portrait);
/// it means something only when `lanes` is 0. Orientation-neutral, like the
/// lane/slot model it describes.
///
/// A window remembers this for EVERY other window of its workspace, not
/// only its nearest neighbour, so it can be put back in the right place
/// among whichever of them are on screen when it returns: anchoring on one
/// neighbour put it right of (or under) that one even when the others said
/// it belonged on its left.
struct RelativeOffset: Codable, Hashable {
    var lanes: Int
    var slots: Int

    /// The same relation seen from the other window.
    var inverted: RelativeOffset { RelativeOffset(lanes: -lanes, slots: -slots) }
}

/// Where a window goes among the windows of a grid, as indices into that
/// grid (lanes in order, slots in order within each).
enum RelativePlacement: Equatable {
    /// A row of the `lane`th lane, at the `slot`th position (the window then
    /// at that position, and those after it, move down one).
    case join(lane: Int, slot: Int)
    /// A lane of its own, at the `lane`th position (the lane then there,
    /// and those after it, move right one).
    case newLane(at: Int)
}

enum RelativePosition {
    /// The place for a window among `grid`, where each entry is where that
    /// window was relative to the one being placed (nil: not known). Every
    /// candidate spot is scored against every known window: first how many
    /// end up on the wrong side of it (left instead of right, another column
    /// instead of the same, above instead of below), then how far the
    /// distances in lanes and slots are from the remembered ones. Joining a
    /// lane is a candidate only where a known window shared the column.
    /// Ties go to the earlier spot. nil when no window in the grid is known.
    static func bestPlacement(_ grid: [[RelativeOffset?]]) -> RelativePlacement? {
        guard grid.contains(where: { $0.contains { $0 != nil } }) else { return nil }
        typealias Score = (wrongSide: Int, distance: Int)
        func sign(_ x: Int) -> Int { x > 0 ? 1 : x < 0 ? -1 : 0 }
        func add(_ s: inout Score, actual: Int, saved: Int) {
            if sign(actual) != sign(saved) { s.wrongSide += 1 }
            s.distance += abs(actual - saved)
        }
        var best: (placement: RelativePlacement, score: Score)? = nil
        func consider(_ p: RelativePlacement, _ s: Score) {
            if let b = best, (b.score.wrongSide, b.score.distance) <= (s.wrongSide, s.distance) { return }
            best = (p, s)
        }
        for at in 0 ... grid.count {
            var s: Score = (0, 0)
            for (i, lane) in grid.enumerated() {
                for saved in lane.compactMap({ $0 }) {
                    add(&s, actual: i < at ? i - at : i - at + 1, saved: saved.lanes)
                }
            }
            consider(.newLane(at: at), s)
        }
        for (j, mates) in grid.enumerated() where mates.contains(where: { $0?.lanes == 0 }) {
            for at in 0 ... mates.count {
                var s: Score = (0, 0)
                for (i, lane) in grid.enumerated() {
                    for (k, saved) in lane.enumerated() {
                        guard let saved else { continue }
                        add(&s, actual: i - j, saved: saved.lanes)
                        if i == j, saved.lanes == 0 { add(&s, actual: k < at ? k - at : k - at + 1, saved: saved.slots) }
                    }
                }
                consider(.join(lane: j, slot: at), s)
            }
        }
        return best?.placement
    }

    /// Every window's position relative to every other, from a grid of
    /// lanes (each its windows in slot order): what `ArrangementStore`
    /// records at each save. `offsets[a][b]` is where `b` is seen from `a`.
    static func offsets<Key: Hashable>(_ lanes: [[Key]]) -> [Key: [Key: RelativeOffset]] {
        var out: [Key: [Key: RelativeOffset]] = [:]
        for (i, lane) in lanes.enumerated() {
            for (k, a) in lane.enumerated() {
                var mine: [Key: RelativeOffset] = [:]
                for (j, other) in lanes.enumerated() {
                    for (l, b) in other.enumerated() where b != a {
                        mine[b] = RelativeOffset(lanes: j - i, slots: i == j ? l - k : 0)
                    }
                }
                out[a] = mine
            }
        }
        return out
    }
}
