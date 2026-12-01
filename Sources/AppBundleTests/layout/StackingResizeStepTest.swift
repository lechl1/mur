import CoreGraphics
@testable import AppBundle
import Common
import Testing

@Suite("StackingResizeStep")
struct StackingResizeStepTest {
    // MARK: ladder snapping

    @Test func ladderIsSymmetricAroundHalf() {
        let ladder = StackingResize.resizeFractionLadder
        // Always contains 1/2 exactly once.
        let halfIdx = ladder.firstIndex(of: 0.5)
        #expect(halfIdx != nil)
        // Endpoints: 1/16 and 15/16.
        #expect(abs((ladder.first ?? 0) - (1.0 / 16.0)) < 0.001)
        #expect(abs((ladder.last ?? 0) - (15.0 / 16.0)) < 0.001)
    }

    @Test func nearestLadderIndexFindsExactMatch() {
        let idx = StackingResize.nearestLadderIndex(for: 0.5)
        #expect(StackingResize.resizeFractionLadder[idx] == 0.5)
    }

    // MARK: lane resize — shrink walks fractions toward 1/16

    @Test func shrinkLaneAtFiftyPercent() {
        // 2 lanes, both 1.0 → each at 50%. Shrink lane 0 → ladder
        // contains a midpoint between 1/2 and 1/3, so the first step
        // lands on (1/2 + 1/3)/2 = 5/12 ≈ 0.4167.
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        StackingResize.resizeLane(layout: layout, lane: 0, signum: -1)
        let total = layout.laneWeight(lane: 0) + layout.laneWeight(lane: 1)
        let f0 = layout.laneWeight(lane: 0) / total
        #expect(abs(f0 - 5.0 / 12.0) < 0.01)
    }

    @Test func shrinkLaneClampsAtSixteenth() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        for _ in 0 ..< 30 {
            StackingResize.resizeLane(layout: layout, lane: 0, signum: -1)
        }
        let total = layout.laneWeight(lane: 0) + layout.laneWeight(lane: 1)
        let f0 = layout.laneWeight(lane: 0) / total
        #expect(f0 >= (1.0 / 16.0) - 0.001)
        #expect(f0 <= (1.0 / 16.0) + 0.01)
    }

    // MARK: lane resize — grow walks fractions toward 15/16

    @Test func growLaneAtFiftyPercent() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        StackingResize.resizeLane(layout: layout, lane: 0, signum: +1)
        let total = layout.laneWeight(lane: 0) + layout.laneWeight(lane: 1)
        let f0 = layout.laneWeight(lane: 0) / total
        // 1/2 → midpoint(1/2, 2/3) = 7/12 ≈ 0.583.
        #expect(abs(f0 - 7.0 / 12.0) < 0.01)
    }

    @Test func growLaneClampsAtFifteenSixteenths() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        for _ in 0 ..< 30 {
            StackingResize.resizeLane(layout: layout, lane: 0, signum: +1)
        }
        let total = layout.laneWeight(lane: 0) + layout.laneWeight(lane: 1)
        let f0 = layout.laneWeight(lane: 0) / total
        #expect(f0 <= (15.0 / 16.0) + 0.001)
        #expect(f0 >= (15.0 / 16.0) - 0.01)
    }

    // MARK: slot resize

    @Test func shrinkSlotAtFiftyPercent() {
        // Two slots stacked in lane 0, equal weights → 50/50. Shrink
        // lands on midpoint(1/2, 1/3) = 5/12.
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .single(lane: 0, slot: 0))
        layout.place(2, at: .single(lane: 0, slot: 1))
        StackingResize.resizeSlot(layout: layout, lane: 0, slot: 0, signum: -1)
        let w0 = layout.slotWeight(lane: 0, slot: 0)
        let w1 = layout.slotWeight(lane: 0, slot: 1)
        let f0 = w0 / (w0 + w1)
        #expect(abs(f0 - 5.0 / 12.0) < 0.01)
    }

    // MARK: no-op when only one lane is used (no others to absorb)

    @Test func resizeSingleUsedLaneIsNoOp() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        let before = layout.laneWeight(lane: 0)
        StackingResize.resizeLane(layout: layout, lane: 0, signum: -1)
        #expect(layout.laneWeight(lane: 0) == before)
    }

    @Test func shrinkingAColumnByKeyGrowsTheOther() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.setLaneAbsoluteWidth(0.5, lane: 0)
        layout.setLaneAbsoluteWidth(0.5, lane: 1)
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: -1)
        #expect(abs(layout.laneWeight(lane: 0) - 0.4) < 1e-6)
        #expect(abs(layout.laneWeight(lane: 1) - 0.6) < 1e-6)
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: +1)
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: +1)
        #expect(abs(layout.laneWeight(lane: 0) - 0.6) < 1e-6)
        #expect(abs(layout.laneWeight(lane: 1) - 0.4) < 1e-6)
    }

    @Test func resizingACentredStripFillsTheScreen() {
        // Two 0.3 columns render as a centred 0.6 strip (below the 0.75 fill
        // threshold). One key press on either side makes the pair reach both
        // edges.
        for signum in [-1, +1] {
            let layout = StackingLayout(shape: .landscapeDefault)
            layout.place(1, at: .soleSlot(lane: 0))
            layout.place(2, at: .soleSlot(lane: 1))
            layout.setLaneAbsoluteWidth(0.3, lane: 0)
            layout.setLaneAbsoluteWidth(0.3, lane: 1)
            StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: signum)
            let w0 = layout.laneWeight(lane: 0)
            #expect(abs(w0 - (0.3 + Double(signum) * 0.1)) < 1e-6)
            #expect(abs(w0 + layout.laneWeight(lane: 1) - 1) < 1e-6)
        }
    }

    @Test func aLoneColumnResizesByKeyOnItsOwn() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        let before = layout.laneWeight(lane: 0)
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: +1)
        #expect(abs(layout.laneWeight(lane: 0) - (before + 0.1)) < 1e-6)
    }

    @Test func aColumnAtItsMinimumGrowsBackInProportion() {
        // Workspace 6: a terminal, Brave (can't go under 606pt, its weight
        // below that) and a file manager, on a 2056pt screen.
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(3, at: .soleSlot(lane: 2))
        layout.setLaneWeights([0.294, 0.156, 0.55] + Array(repeating: 1, count: layout.shape.lanes - 3))
        layout.raiseMinimumSize(2, to: CGSize(width: 606, height: 0))
        let axis = (full: CGFloat(2056), innerGap: CGFloat(0))
        let extents = { layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2056, innerGap: 0).extents }
        let start = extents()
        #expect(abs(start[1] - 606) < 0.5)

        // Growing the terminal: Brave stays at its minimum, the file manager gives.
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: +1, axis: axis)
        #expect(abs(extents()[1] - 606) < 0.5)
        #expect(extents()[2] < start[2] - 1)

        // Shrinking it back: every column is where it started.
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: -1, axis: axis)
        for (now, then) in zip(extents(), start) { #expect(abs(now - then) < 0.5) }

        // Shrinking it further: Brave and the file manager keep their shares
        // of the room.
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: -1, axis: axis)
        let now = extents()
        #expect(now[1] > 606 + 1)
        #expect(abs(now[1] / now[2] - start[1] / start[2]) < 1e-6)
    }

    // MARK: resize-step

    @Test func keyStepIsAPercentClampedToOneToFifty() {
        #expect(abs(StackingResize.keyStep(5) - 0.05) < 1e-9)
        #expect(abs(StackingResize.keyStep(0) - 0.01) < 1e-9)
        #expect(abs(StackingResize.keyStep(80) - 0.5) < 1e-9)
    }

    @Test func aColumnMovesByTheConfiguredStep() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.setLaneAbsoluteWidth(0.5, lane: 0)
        layout.setLaneAbsoluteWidth(0.5, lane: 1)
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: -1, step: StackingResize.keyStep(5))
        #expect(abs(layout.laneWeight(lane: 0) - 0.45) < 1e-6)
        #expect(abs(layout.laneWeight(lane: 1) - 0.55) < 1e-6)
    }

    @Test func aRowMovesByTheConfiguredStep() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .single(lane: 0, slot: 0))
        layout.place(2, at: .single(lane: 0, slot: 1))
        StackingResize.resizeSlot(layout: layout, lane: 0, slot: 0, signum: +1, step: StackingResize.keyStep(5))
        let w0 = layout.slotWeight(lane: 0, slot: 0)
        let w1 = layout.slotWeight(lane: 0, slot: 1)
        #expect(abs(w0 / (w0 + w1) - 0.55) < 1e-6)
    }
}
