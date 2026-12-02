@testable import AppBundle
import AppKit
import Common
import XCTest

/// mur — only an AXWindow is a window: a link-hover bubble or tooltip
/// (`AXHelpTag`) is a popup, whatever else it says about itself.
final class HoverBubbleWindowTypeTest: XCTestCase {
    private func element(role: String, subrole: String) -> [String: Json] {
        Json.newOrDieRecursive([
            "AXRole": role,
            "AXSubrole": subrole,
            "AXTitle": "https://www.example.com/no/no/p/sofa",
            "AXFocused": false,
            "AXMain": false,
            "Aero.axWindowId": 28861,
        ] as [String: Any]).asDictOrDie
    }

    func testAHelpTagIsAPopupEvenWithAStandardSubrole() {
        let axApp: [String: Json] = [:]
        let tag = element(role: "AXHelpTag", subrole: kAXStandardWindowSubrole)
        XCTAssertEqual(tag.getWindowType(axApp: axApp, .braveBrowser, .regular, .normalWindow), .popup)
        // The same element as an AXWindow is a window: the role decided.
        let window = element(role: kAXWindowRole, subrole: kAXStandardWindowSubrole)
        XCTAssertNotEqual(window.getWindowType(axApp: axApp, .braveBrowser, .regular, .normalWindow), .popup)
    }
}
