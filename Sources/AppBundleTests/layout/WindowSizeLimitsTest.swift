@testable import AppBundle
import Common
import XCTest

/// A learned minimum or maximum belongs to the window, not to the workspace
/// it was learned on (`WindowSizeLimits`).
@MainActor
final class WindowSizeLimitsTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    /// Spotify moved to another workspace overlapped its neighbour there
    /// for ~1.85s while the fill check learned its minimum again.
    func testALearnedMinimumFollowsTheWindowToAnotherWorkspace() {
        let a = Workspace.get(byName: "a")
        let b = Workspace.get(byName: "b")
        a.stackingLayout.place(1, at: .soleSlot(lane: 0))
        a.stackingLayout.raiseMinimumSize(1, to: CGSize(width: 800, height: 0))
        a.stackingLayout.lowerMaximumSize(1, to: CGSize(width: CGFloat.infinity, height: 300))

        _ = a.stackingLayout.remove(1)
        b.stackingLayout.place(2, at: .soleSlot(lane: 0))
        b.stackingLayout.place(1, at: .soleSlot(lane: 1))

        XCTAssertEqual(b.stackingLayout.minimumSizes[1]?.width, 800)
        XCTAssertEqual(b.stackingLayout.maximumSizes[1]?.height, 300)
        // And the layout there honours it from the first pass.
        let rect = Rect(topLeftX: 0, topLeftY: 0, width: 1600, height: 1000)
        XCTAssertGreaterThanOrEqual(b.stackingLayout.resolveRect(for: 1, in: rect, innerGap: 0)?.width ?? 0, 800)
    }

    func testAClosedWindowsLimitsAreForgotten() {
        let limits = WindowSizeLimits()
        limits.raiseMinimumSize(1, to: CGSize(width: 800, height: 0))
        limits.lowerMaximumSize(1, to: CGSize(width: CGFloat.infinity, height: 300))
        limits.raiseMinimumSize(2, to: CGSize(width: 500, height: 0))

        limits.forget(1)

        XCTAssertNil(limits.minimumSizes[1])
        XCTAssertNil(limits.maximumSizes[1])
        XCTAssertEqual(limits.minimumSizes[2]?.width, 500)
    }

    func testALayoutOfItsOwnKeepsItsOwnLimits() {
        let alone = StackingLayout()
        alone.raiseMinimumSize(1, to: CGSize(width: 800, height: 0))
        XCTAssertNil(windowSizeLimits.minimumSizes[1])
    }
}
