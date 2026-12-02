@testable import AppBundle
import AppKit
import XCTest

/// The window levels are kept, off-screen windows included, and a full
/// refresh asks the window server for its list once. A miss used to rebuild
/// the whole cache from the on-screen windows, so a minimized popup missed
/// on every refresh, and `updateGhostWindows` listed every window again.
@MainActor
final class WindowLevelCacheTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    private let fake = FakeWindowSystem.shared

    /// Opened and listed by the window server. Ids unused elsewhere: the
    /// level cache outlives a test.
    private func open(_ id: UInt32, layer: Int = 0) {
        fake.openWindow(FakeWindowSystem.FakeWindow(
            windowId: id, pid: TestApp.shared.pid, title: "popup \(id)",
            frame: CGRect(x: 0, y: 0, width: 400, height: 300), layer: layer,
        ))
        fake.settle()
    }

    func testAMinimizedWindowHasItsLevel() {
        open(91001, layer: 3)
        fake.minimize(91001)
        XCTAssertEqual(getWindowLevel(for: 91001), .alwaysOnTopWindow)
        // Kept: asking again doesn't list the windows again.
        let before = fake.windowServerListCount
        XCTAssertEqual(getWindowLevel(for: 91001), .alwaysOnTopWindow)
        XCTAssertEqual(fake.windowServerListCount, before)
    }

    /// The popups' levels and the ghost check share one list per refresh,
    /// and a window the list doesn't have isn't asked about again.
    func testARefreshListsTheWindowsOnce() {
        open(92001)
        fake.minimize(92001)
        let before = fake.windowServerListCount
        $windowServerListOfRefresh.withValue(WindowServerListOfRefresh()) {
            for _ in 0 ..< 3 { XCTAssertNil(getWindowLevel(for: 92999)) }
            XCTAssertEqual(getWindowLevel(for: 92001), .normalWindow)
            XCTAssertEqual(windowServerGhostIds(among: [92001]), [])
        }
        XCTAssertEqual(fake.windowServerListCount - before, 1)
    }

    /// A miss lasts one refresh: the window server lists a new window late.
    func testTheNextRefreshAsksAgain() {
        fake.openWindow(FakeWindowSystem.FakeWindow(
            windowId: 93001, pid: TestApp.shared.pid, title: "late",
            frame: CGRect(x: 0, y: 0, width: 400, height: 300),
        ))
        $windowServerListOfRefresh.withValue(WindowServerListOfRefresh()) {
            XCTAssertNil(getWindowLevel(for: 93001))
        }
        fake.settle()
        $windowServerListOfRefresh.withValue(WindowServerListOfRefresh()) {
            XCTAssertEqual(getWindowLevel(for: 93001), .normalWindow)
        }
    }
}
