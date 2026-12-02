@testable import AppBundle
import XCTest

/// What sets off the coordinated restore, and how the save sweep coalesces.
@MainActor
final class RestoreTriggerTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    /// A popup (a browser's hover bubble) has no tile to restore.
    func testPopupsSkipTheRestore() {
        let workspace = Workspace.get(byName: name)
        let tiled = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let popup = TestWindow.new(id: 2, parent: macosPopupWindowsContainer)
        defer { popup.unbindFromParent() }
        XCTAssertTrue(needsCoordinatedRestore(tiled))
        XCTAssertFalse(needsCoordinatedRestore(popup))
    }

    func testAnEmptyBatchRunsOnlyTheFirstTime() {
        XCTAssertTrue(coordinatedRestoreHasWork(batch: [], isFirst: true))
        XCTAssertFalse(coordinatedRestoreHasWork(batch: [], isFirst: false))
        XCTAssertTrue(coordinatedRestoreHasWork(batch: [7], isFirst: false))
    }

    /// Requests while a sweep runs don't cancel it: they queue ONE more.
    func testSweepRequestsCoalesce() async {
        var runs = 0
        var cancelledRuns = 0
        let runner = CoalescingRunner {
            runs += 1
            try? await Task.sleep(nanoseconds: 20_000_000)
            if Task.isCancelled { cancelledRuns += 1 }
        }
        runner.request()
        await Task.yield()
        runner.request()
        runner.request()
        runner.request()
        await runner.waitIdle()
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(cancelledRuns, 0)

        // Idle again: the next request runs at once, on its own.
        runner.request()
        await runner.waitIdle()
        XCTAssertEqual(runs, 3)
    }
}
