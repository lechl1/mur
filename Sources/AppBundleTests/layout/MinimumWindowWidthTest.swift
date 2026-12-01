import CoreGraphics
@testable import AppBundle
import Testing

@Suite("MinimumWindowWidth")
struct MinimumWindowWidthTest {
    @Test func aNarrowColumnIsWidenedToTheMinimum() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.setLaneAbsoluteWidth(0.1, lane: 0)
        layout.setLaneAbsoluteWidth(0.9, lane: 1)
        layout.minimumWindowWidth = 380
        let extents = layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2000, innerGap: 0).extents
        #expect(abs(extents[0] - 380) < 1e-6)
        #expect(abs(extents[1] - 1620) < 1e-6)
    }

    @Test func columnsThatCantAllHaveItShareTheScreenEvenly() {
        let layout = StackingLayout(shape: .landscapeDefault)
        for i in 0 ..< 6 { layout.place(WindowId(i + 1), at: .soleSlot(lane: i)) }
        layout.setLaneAbsoluteWidth(0.5, lane: 0)
        layout.minimumWindowWidth = 380
        let extents = layout.laneExtents(used: layout.usedLanes, laneAxisFull: 1800, innerGap: 0).extents
        for e in extents { #expect(abs(e - 300) < 1e-6) }
        #expect(abs(extents.reduce(0, +) - 1800) < 1e-6)
    }

    @Test func inPortraitItIsTheWidthOfAWindowInARow() {
        let layout = StackingLayout(shape: .portraitDefault)
        layout.place(1, at: .single(lane: 0, slot: 0))
        layout.place(2, at: .single(lane: 0, slot: 1))
        layout.setSlotWeights(lane: 0, weights: [0.1, 0.9])
        layout.minimumWindowWidth = 380
        let extents = layout.slotExtents(lane: 0, usable: 1200)
        #expect(abs(extents[0] - 380) < 1e-6)
        #expect(abs(extents[1] - 820) < 1e-6)
        // Lanes are rows in portrait: their heights are left alone.
        #expect(layout.laneMinimums(used: [0], usable: 2000) == [0])
    }

    @Test func aWindowsOwnHigherMinimumWins() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(3, at: .soleSlot(lane: 2))
        layout.minimumWindowWidth = 380
        layout.raiseMinimumSize(2, to: CGSize(width: 606, height: 0))
        #expect(layout.laneMinimums(used: layout.usedLanes, usable: 2000) == [380, 606, 380])
        // Crowded: the shared floor shrinks, the window's own minimum doesn't.
        #expect(layout.laneMinimums(used: layout.usedLanes, usable: 900) == [300, 606, 300])
    }
}
