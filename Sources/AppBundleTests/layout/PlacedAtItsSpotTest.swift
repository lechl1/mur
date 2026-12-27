@testable import AppBundle
import Common
import XCTest

/// A window that goes straight back to a spot remembered for it is left
/// there by the coordinated restore. In restore mode the restore placed it
/// again from the saved file: the filemanager, reopened after mur's
/// reinstall, moved twice.
@MainActor
final class PlacedAtItsSpotTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    func testAWindowBackInItsSpotSkipsTheRestore() {
        let a = Workspace.get(byName: "a")
        let creeper = TestWindow.new(id: 1, parent: a.rootTilingContainer)
        let files = TestWindow.new(id: 2, parent: a.rootTilingContainer)
        a.stackingLayout.place(1, at: .single(lane: 0, slot: 0))
        a.stackingLayout.place(2, at: .single(lane: 0, slot: 1))
        a.stackingLayout.park(2)

        tryRegisterInStackingLayout(files)
        XCTAssertEqual(a.stackingLayout.placements[2], .single(lane: 0, slot: 1))
        XCTAssertTrue(placedAtItsSpotIds.contains(2))

        restoreWindowStateOnRegister(files)
        XCTAssertFalse(pendingRestoreIds.contains(2))
        XCTAssertFalse(placedAtItsSpotIds.contains(2))
        XCTAssertEqual(a.stackingLayout.placements[2], .single(lane: 0, slot: 1))
        _ = creeper
    }

    func testANewWindowStillGoesThroughTheRestore() {
        let a = Workspace.get(byName: "a")
        let window = TestWindow.new(id: 3, parent: a.rootTilingContainer)

        tryRegisterInStackingLayout(window)
        // Not marked: the restore still looks at it (opened while mur runs,
        // it then keeps this cell outside restore mode, `openedLaterIds`).
        XCTAssertFalse(placedAtItsSpotIds.contains(3))
    }
}
