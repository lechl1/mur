@testable import AppBundle
import Common
import Foundation
import Testing

/// A resize held back by a learned minimum asks the window again
/// (`heldByLearnedMinimums`, `probeLearnedMinimums`).
@Suite("learned minimum probe", .serialized)
@MainActor
struct LearnedMinimumProbeTest {
    init() { setUpWorkspacesForTests() }

    private let axis = (full: CGFloat(2056), innerGap: CGFloat(0))

    /// Workspace 6, 2026-12-04: a terminal column at the 380pt floor,
    /// creeper, and two Brave windows as rows of one column, learned 968pt
    /// wide after Brave was busy for a moment. Brave takes 500pt. Ids 1-4.
    private func workspaceSix(braveMinimum: CGSize) -> StackingLayout {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.minimumWindowWidth = 380
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(3, at: .single(lane: 2, slot: 0))
        layout.place(4, at: .single(lane: 2, slot: 1))
        layout.setLaneWeights([0.185, 0.344, 0.471] + Array(repeating: 1, count: layout.shape.lanes - 3))
        for id in [WindowId(3), 4] {
            layout.raiseMinimumSize(id, to: CGSize(width: 968, height: 0))
            let x = 1088.0, y = id == 3 ? 0.0 : 645.0
            let window = TestWindow.new(id: id, parent: Workspace.get(byName: "a").rootTilingContainer,
                                        rect: Rect(topLeftX: x, topLeftY: y, width: 968, height: 645))
            FakeWindowSystem.shared.updateWindow(window.windowId) { $0.minSize = braveMinimum }
        }
        return layout
    }

    private func extents(_ layout: StackingLayout) -> [CGFloat] {
        layout.laneExtents(used: layout.usedLanes, laneAxisFull: axis.full, innerGap: axis.innerGap).extents
    }

    @Test func growingAColumnBesideALearnedMinimumNamesItsWindows() {
        let layout = workspaceSix(braveMinimum: CGSize(width: 500, height: 0))
        let before = extents(layout)
        let held = StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        // Nothing could give: the terminal is at the floor, Brave at 968.
        for (now, then) in zip(extents(layout), before) { #expect(abs(now - then) < 1) }
        #expect(Set(held.keys) == [3, 4])
        for wanted in held.values { #expect(wanted < 968 - 1) }
    }

    @Test func aWindowThatTakesLessLosesItsLearnedMinimumAndTheResizeGoesThrough() async {
        let layout = workspaceSix(braveMinimum: CGSize(width: 500, height: 0))
        let held = StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        #expect(await probeLearnedMinimums(held, layout: layout))
        #expect(layout.minimumSizes[3] == nil)
        #expect(layout.minimumSizes[4] == nil)

        let creeperBefore = extents(layout)[1]
        StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        #expect(extents(layout)[1] > creeperBefore + 50)
        #expect(extents(layout)[2] < 968 - 50)
    }

    /// Asked for less than its real minimum, the app answers that minimum:
    /// the learned one comes down to it, not below.
    @Test func aWindowThatTakesSomeOfItIsRelearnedAtWhatItTook() async {
        let layout = workspaceSix(braveMinimum: CGSize(width: 900, height: 0))
        let held = StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        #expect(await probeLearnedMinimums(held, layout: layout))
        #expect(layout.minimumSizes[3]?.width == 900)
    }

    /// Spotify really can't go narrower: asked again, it stays, and so does
    /// its minimum.
    @Test func aRealMinimumStays() async throws {
        let layout = workspaceSix(braveMinimum: CGSize(width: 968, height: 0))
        let held = StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        #expect(await probeLearnedMinimums(held, layout: layout) == false)
        #expect(layout.minimumSizes[3]?.width == 968)
        let window = try #require(Window.get(byId: 3))
        #expect(try await window.getAxRect()?.width == 968)
    }

    /// A drag pressing on it doesn't write the window on every event.
    @Test func aWindowIsAskedAtMostOncePerInterval() async {
        let layout = workspaceSix(braveMinimum: CGSize(width: 968, height: 0))
        let held = StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        let start = Date.now
        _ = await probeLearnedMinimums(held, layout: layout, now: start)
        FakeWindowSystem.shared.updateWindow(3) { $0.minSize = .zero }
        #expect(await probeLearnedMinimums(held, layout: layout, now: start + 0.5) == false)
        #expect(await probeLearnedMinimums(held, layout: layout, now: start + learnedMinimumProbeInterval))
    }

    /// A column at a minimum the window really has isn't named: only the
    /// floor every window has would leave it narrower.
    @Test func aColumnAtTheFloorIsNotNamed() {
        let layout = workspaceSix(braveMinimum: .zero)
        for id in [WindowId(3), 4] { layout.sizeLimits.relearnMinimum(id, landscape: true, to: 0) }
        #expect(layout.minimumSizes[3] == nil)
        let held = StackingResize.resizeLaneWidth(layout: layout, lane: 1, signum: +1, step: 0.05, axis: axis)
        #expect(held.isEmpty)
    }
}
