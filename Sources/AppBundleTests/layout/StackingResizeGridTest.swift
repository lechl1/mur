import CoreGraphics
@testable import AppBundle
import Common
import Testing

/// A key resize stops at every multiple of the step on its closest line of
/// the grid (`resize-snap-to-grid`, `resize-grid-divisions`, the room the
/// windows share with gaps left out), and at k/n for every n up to 7.
@Suite("StackingResizeGrid")
struct StackingResizeGridTest {
    private func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1e-9 }

    private func walk(from start: CGFloat, signum: Int, presses: Int) -> [CGFloat] {
        var at = start
        var seen: [CGFloat] = []
        for _ in 0 ..< presses {
            at = StackingResize.gridStep(from: at, signum: signum, step: 0.05, divisions: 210)
            seen.append(at)
        }
        return seen
    }

    /// 1/2 … 1/7 (and their complements), growing from the smallest stop
    /// and shrinking from the largest.
    @Test func everyEqualSplitUpToSevenIsReachableBothWays() {
        let up = walk(from: 0.0, signum: +1, presses: 60)
        let down = walk(from: 1.0, signum: -1, presses: 60)
        for n in 2 ... 7 {
            for k in 1 ..< n {
                let f = CGFloat(k) / CGFloat(n)
                #expect(up.contains { near($0, f) }, "\(k)/\(n) growing")
                #expect(down.contains { near($0, f) }, "\(k)/\(n) shrinking")
            }
        }
    }

    /// A 5% step is 10.5 of 210 parts: 45% lands on line 95.
    @Test func aStepMultipleLandsOnItsClosestLine() {
        let stops = StackingResize.keyResizeStops(step: 0.05, divisions: 210)
        #expect(stops.contains { near($0, 95 / 210) })
    }

    /// The stops are the same whichever way they're reached.
    @Test func aPressAndItsOppositeComeBack() {
        for start in StackingResize.keyResizeStops(step: 0.05, divisions: 210).dropFirst().dropLast() {
            let there = StackingResize.gridStep(from: start, signum: +1, step: 0.05, divisions: 210)
            #expect(near(StackingResize.gridStep(from: there, signum: -1, step: 0.05, divisions: 210), start))
        }
    }

    @Test func aSizeOffTheStopsGoesToTheNextOneInItsDirection() {
        #expect(near(StackingResize.gridStep(from: 0.43, signum: +1, step: 0.05, divisions: 210), 95 / 210))
        #expect(near(StackingResize.gridStep(from: 0.43, signum: -1, step: 0.05, divisions: 210), 3.0 / 7))
    }

    @Test func withoutAGridItIsThePlainStep() {
        #expect(near(StackingResize.gridStep(from: 0.43, signum: +1, step: 0.05, divisions: nil), 0.48))
    }

    /// Two columns: growing the narrower one gives each exactly half.
    @Test func twoColumnsReachFiftyFifty() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.setLaneWeights([0.4, 0.6] + Array(repeating: 1, count: layout.shape.lanes - 2))
        for _ in 0 ..< 10 where abs(layout.laneWeight(lane: 0) - 0.5) > 1e-6 {
            StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: +1, step: 0.05, divisions: 210)
        }
        #expect(abs(layout.laneWeight(lane: 0) - layout.laneWeight(lane: 1)) < 1e-6)
    }

    /// Three columns: the middle one reaches a third.
    @Test func aColumnReachesAThird() {
        let layout = StackingLayout(shape: .landscapeDefault)
        for lane in 0 ..< 3 { layout.place(WindowId(lane + 1), at: .soleSlot(lane: lane)) }
        layout.setLaneWeights([0.25, 0.5, 0.25] + Array(repeating: 1, count: layout.shape.lanes - 3))
        for _ in 0 ..< 10 where abs(layout.laneWeight(lane: 1) - 1.0 / 3) > 1e-6 {
            StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: -1, step: 0.05, divisions: 210)
        }
        #expect(abs(layout.laneWeight(lane: 1) - 1.0 / 3) < 1e-6)
    }

    @Test func twoRowsReachFiftyFifty() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: TileSpan(lane0: 0, lane1: 0, slot0: 0, slot1: 0))
        layout.place(2, at: TileSpan(lane0: 0, lane1: 0, slot0: 1, slot1: 1))
        layout.setSlotWeights(lane: 0, weights: [0.6, 0.4])
        for _ in 0 ..< 10 {
            let total = layout.slotWeight(lane: 0, slot: 0) + layout.slotWeight(lane: 0, slot: 1)
            if abs(layout.slotWeight(lane: 0, slot: 0) / total - 0.5) < 1e-6 { break }
            StackingResize.resizeSlot(layout: layout, lane: 0, slot: 0, signum: -1, step: 0.05, divisions: 210)
        }
        #expect(abs(layout.slotWeight(lane: 0, slot: 0) - layout.slotWeight(lane: 0, slot: 1)) < 1e-6)
    }
}
