import CoreGraphics
@testable import AppBundle
import Testing

/// A window restored into a column that already has a window keeps that
/// column's width (a row's height in portrait), unless that is less than
/// the window's minimum: then the column grows to the minimum.
@Suite("RestoredLaneWidth")
struct RestoredLaneWidthTest {
    @Test func aColumnOnScreenKeepsItsWidthOverTheRestoredWindowsSavedOne() {
        // Window 1 was on screen at 0.3; window 9 is restored into its
        // column and was saved in a 0.6 column.
        #expect(restoredLaneWidth([1, 9], onScreen: [1: 0.3], saved: [9: 0.6]) == 0.3)
        #expect(restoredLaneWidth([9, 1], onScreen: [1: 0.3], saved: [9: 0.6]) == 0.3)
    }

    @Test func aColumnOfRestoredWindowsOnlyGetsItsSavedWidth() {
        #expect(restoredLaneWidth([9, 8], onScreen: [1: 0.3], saved: [8: 0.6]) == 0.6)
        #expect(restoredLaneWidth([9], onScreen: [:], saved: [:]) == nil)
    }

    @Test func theColumnGrowsOnlyToTheRestoredWindowsMinimum() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(9, at: .single(lane: 0, slot: 1))
        layout.setLaneAbsoluteWidth(restoredLaneWidth([1, 9], onScreen: [1: 0.3, 2: 0.7], saved: [9: 0.6])!, lane: 0)
        layout.setLaneAbsoluteWidth(0.7, lane: 1)
        // No minimum, or one it fits: the column keeps its 0.3.
        #expect(abs(layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2000, innerGap: 0).extents[0] - 600) < 1e-6)
        layout.raiseMinimumSize(9, to: CGSize(width: 500, height: 0))
        #expect(abs(layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2000, innerGap: 0).extents[0] - 600) < 1e-6)
        // A minimum above it: exactly the minimum, the other column gives.
        layout.raiseMinimumSize(9, to: CGSize(width: 800, height: 0))
        let extents = layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2000, innerGap: 0).extents
        #expect(abs(extents[0] - 800) < 1e-6)
        #expect(abs(extents[1] - 1200) < 1e-6)
    }

    @Test func inPortraitTheRowGrowsToTheRestoredWindowsMinimumHeight() {
        let layout = StackingLayout(shape: .portraitDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(9, at: .single(lane: 0, slot: 1))
        layout.setLaneAbsoluteWidth(0.3, lane: 0)
        layout.setLaneAbsoluteWidth(0.7, lane: 1)
        // Its width doesn't count in portrait: a row's lane axis is height.
        layout.raiseMinimumSize(9, to: CGSize(width: 5000, height: 500))
        #expect(abs(layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2000, innerGap: 0).extents[0] - 600) < 1e-6)
        layout.raiseMinimumSize(9, to: CGSize(width: 5000, height: 900))
        let extents = layout.laneExtents(used: layout.usedLanes, laneAxisFull: 2000, innerGap: 0).extents
        #expect(abs(extents[0] - 900) < 1e-6)
        #expect(abs(extents[1] - 1100) < 1e-6)
    }
}
