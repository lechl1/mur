@testable import AppBundle
import Common
import Foundation
import Testing

/// A window whose minimum size can't fit beside the others moves to a column
/// of its own, or a row of another column, else floats centred at 80% of the
/// screen (`OverflowingWindows.swift`).
@Suite("overflowing minimums", .serialized)
@MainActor
struct OverflowingWindowsTest {
    init() { setUpWorkspacesForTests() }

    private let screen = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)

    private func move(_ layout: StackingLayout) -> StackingLayout.OverflowMove? {
        layout.overflowMove(laneAxis: screen.width, slotAxis: screen.height, innerGap: 0)
    }

    @Test func minimumsThatFitMoveNothing() {
        let layout = StackingLayout()
        layout.place(1, at: .single(lane: 0, slot: 0))
        layout.place(2, at: .single(lane: 0, slot: 1))
        layout.raiseMinimumSize(1, to: CGSize(width: 0, height: 500))
        layout.raiseMinimumSize(2, to: CGSize(width: 0, height: 500))
        #expect(move(layout) == nil)
    }

    /// Two rows that can't both be as tall as they must: the one that just
    /// joined takes a column of its own beside it.
    @Test func rowsTooTallForTheColumnSplitIntoColumns() throws {
        let layout = StackingLayout()
        layout.place(1, at: .single(lane: 0, slot: 0))
        layout.place(2, at: .single(lane: 0, slot: 1))
        layout.raiseMinimumSize(1, to: CGSize(width: 0, height: 700))
        layout.raiseMinimumSize(2, to: CGSize(width: 0, height: 600))

        let fix = move(layout)
        #expect(fix == .init(windowId: 2, fix: .ownLane(besideOf: 1)))
        layout.apply(try #require(fix))

        #expect(layout.placements[1] == .soleSlot(lane: 0))
        #expect(layout.placements[2] == .soleSlot(lane: 1))
        #expect(move(layout) == nil)
    }

    /// Columns too wide for the screen together: the newest becomes a row of
    /// the nearest column.
    @Test func columnsTooWideForTheScreenStack() throws {
        let layout = StackingLayout()
        for id: WindowId in 1 ... 3 {
            layout.place(id, at: .soleSlot(lane: Int(id) - 1))
            layout.raiseMinimumSize(id, to: CGSize(width: 800, height: 0))
        }

        let fix = move(layout)
        #expect(fix == .init(windowId: 3, fix: .joinLane(joining: 2)))
        layout.apply(try #require(fix))

        #expect(layout.windows(in: 1) == [2, 3])
        #expect(move(layout) == nil)
    }

    /// A row that wouldn't fit the column it would join is no fix.
    @Test func aColumnThatCantTakeTheRowIsSkipped() {
        let layout = StackingLayout()
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(3, at: .soleSlot(lane: 2))
        layout.raiseMinimumSize(1, to: CGSize(width: 800, height: 300))
        layout.raiseMinimumSize(2, to: CGSize(width: 800, height: 900))
        layout.raiseMinimumSize(3, to: CGSize(width: 800, height: 300))

        #expect(move(layout) == .init(windowId: 3, fix: .joinLane(joining: 1)))
    }

    /// Portrait inverts it: windows side by side in a row too wide for the
    /// screen split into rows.
    @Test func inPortraitARowTooWideSplitsIntoRows() {
        let layout = StackingLayout(shape: .portraitDefault)
        layout.place(1, at: .single(lane: 0, slot: 0))
        layout.place(2, at: .single(lane: 0, slot: 1))
        layout.raiseMinimumSize(1, to: CGSize(width: 700, height: 0))
        layout.raiseMinimumSize(2, to: CGSize(width: 600, height: 0))
        let portrait = layout.overflowMove(laneAxis: 1920, slotAxis: 1080, innerGap: 0)
        #expect(portrait == .init(windowId: 2, fix: .ownLane(besideOf: 1)))
    }

    @Test func aFloatIsEightyPercentWithinItsLimitsAndCentred() {
        #expect(overflowFloatFrame(minimum: nil, maximum: nil, in: screen)
            .isClose(to: Rect(topLeftX: 192, topLeftY: 108, width: 1536, height: 864), eps: 0.01))
        #expect(overflowFloatFrame(minimum: nil, maximum: CGSize(width: 1000, height: CGFloat.infinity), in: screen)
            .isClose(to: Rect(topLeftX: 460, topLeftY: 108, width: 1000, height: 864), eps: 0.01))
        #expect(overflowFloatFrame(minimum: CGSize(width: 0, height: 1000), maximum: nil, in: screen)
            .isClose(to: Rect(topLeftX: 192, topLeftY: 40, width: 1536, height: 1000), eps: 0.01))
    }

    /// Fits neither as a row nor as a column: the layout pass floats it,
    /// centred at 80% of the screen.
    @Test func aWindowThatFitsNowhereFloatsCentred() async throws {
        let a = Workspace.get(byName: "a")
        let first = TestWindow.new(id: 1, parent: a.rootTilingContainer)
        let second = TestWindow.new(id: 2, parent: a.rootTilingContainer)
        a.stackingLayout.place(1, at: .single(lane: 0, slot: 0))
        a.stackingLayout.place(2, at: .single(lane: 0, slot: 1))
        a.stackingLayout.raiseMinimumSize(1, to: CGSize(width: 1000, height: 700))
        a.stackingLayout.raiseMinimumSize(2, to: CGSize(width: 1000, height: 700))

        try await a.layoutWorkspace()

        #expect(second.isFloating)
        #expect(explicitlyFloatingWindowIds.contains(2))
        #expect(a.stackingLayout.placements[2] == nil)
        #expect(!first.isFloating)
        #expect(a.stackingLayout.placements[1] == .soleSlot(lane: 0))
        let visible = a.workspaceMonitor.visibleRect
        let frame = try #require(try await second.getAxRect())
        #expect(frame.isClose(to: overflowFloatFrame(minimum: CGSize(width: 1000, height: 700), maximum: nil, in: visible), eps: 0.5))
    }
}
