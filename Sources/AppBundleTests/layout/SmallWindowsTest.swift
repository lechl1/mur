@testable import AppBundle
import XCTest

final class SmallWindowsTest: XCTestCase {
    func testALinkHoverBubbleIsTooSmallToTile() {
        // Brave's URL bubble: wide, but one line of text tall.
        XCTAssertTrue(isTooSmallToTile(CGSize(width: 420, height: 26)))
        XCTAssertTrue(isTooSmallToTile(CGSize(width: 30, height: 600)))
        XCTAssertTrue(isTooSmallToTile(.zero))
    }

    func testARealWindowTiles() {
        XCTAssertFalse(isTooSmallToTile(CGSize(width: 1171, height: 1289)))
        XCTAssertFalse(isTooSmallToTile(CGSize(width: minTileableSide, height: minTileableSide)))
    }
}
