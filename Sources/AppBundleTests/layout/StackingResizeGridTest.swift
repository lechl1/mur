import CoreGraphics
@testable import AppBundle
import Common
import Testing

/// A key resize lands on the grid (`resize-snap-to-grid`,
/// `resize-grid-size`): the closest multiple of the grid to a step away,
/// and at least the next one in the press's direction.
@Suite("StackingResizeGrid")
struct StackingResizeGridTest {
    // 2100pt and a 210pt grid: one cell is 0.1 of the axis.

    @Test func aStepFromALineGoesToTheNextLine() {
        #expect(abs(StackingResize.gridStep(from: 0.4, signum: +1, step: 0.05, grid: 210, usable: 2100) - 0.5) < 1e-9)
        #expect(abs(StackingResize.gridStep(from: 0.4, signum: -1, step: 0.05, grid: 210, usable: 2100) - 0.3) < 1e-9)
    }

    /// A step shorter than half a cell would round back to where it started.
    @Test func aSmallStepStillMovesOneLine() {
        #expect(abs(StackingResize.gridStep(from: 0.4, signum: +1, step: 0.01, grid: 210, usable: 2100) - 0.5) < 1e-9)
        #expect(abs(StackingResize.gridStep(from: 0.4, signum: -1, step: 0.01, grid: 210, usable: 2100) - 0.3) < 1e-9)
    }

    @Test func aSizeOffTheGridGoesToTheClosestLineInItsDirection() {
        #expect(abs(StackingResize.gridStep(from: 0.43, signum: +1, step: 0.05, grid: 210, usable: 2100) - 0.5) < 1e-9)
        #expect(abs(StackingResize.gridStep(from: 0.43, signum: -1, step: 0.05, grid: 210, usable: 2100) - 0.4) < 1e-9)
    }

    @Test func withoutAGridItIsThePlainStep() {
        #expect(abs(StackingResize.gridStep(from: 0.43, signum: +1, step: 0.05, grid: nil, usable: 2100) - 0.48) < 1e-9)
    }

    @Test func aColumnGrowsToTheNextLine() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.setLaneWeights([0.5, 0.5])
        StackingResize.resizeLaneWidth(layout: layout, lane: 0, signum: +1, step: 0.05, axis: (full: 2100, innerGap: 0), grid: 210)
        #expect(abs(layout.laneWeight(lane: 0) - 0.6) < 1e-6)
        #expect(abs(layout.laneWeight(lane: 1) - 0.4) < 1e-6)
    }

    @Test func aRowGrowsToTheNextLine() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: TileSpan(lane0: 0, lane1: 0, slot0: 0, slot1: 0))
        layout.place(2, at: TileSpan(lane0: 0, lane1: 0, slot0: 1, slot1: 1))
        layout.setSlotWeights(lane: 0, weights: [1, 1])
        // 1050pt column, 210pt grid: a cell is 0.2 of it.
        StackingResize.resizeSlot(layout: layout, lane: 0, slot: 0, signum: +1, step: 0.05, grid: (cell: 210, slotAxis: 1050, innerGap: 0))
        let total = layout.slotWeight(lane: 0, slot: 0) + layout.slotWeight(lane: 0, slot: 1)
        #expect(abs(layout.slotWeight(lane: 0, slot: 0) / total - 0.6) < 1e-6)
    }
}
