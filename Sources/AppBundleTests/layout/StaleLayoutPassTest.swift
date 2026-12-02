@testable import AppBundle
import Common
import XCTest

/// A layout pass waits on the apps (a window's frame, before hiding it), and
/// passes run outside the refresh queue (`syncWindowsOfApp`, the fill
/// check): a command's pass can start and finish while an older one waits.
@MainActor
final class StaleLayoutPassTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    private let onScreen = Rect(topLeftX: 100, topLeftY: 100, width: 600, height: 500)

    /// The user switched to workspace b while a pass hiding b waited for
    /// b's first window: the old pass went on and parked b's windows in
    /// the corner, on the workspace now on screen.
    func testAPassThatWaitedDoesNotHideTheWorkspaceShownMeanwhile() async throws {
        let a = Workspace.get(byName: "a")
        let b = Workspace.get(byName: "b")
        TestWindow.new(id: 3, parent: a.rootTilingContainer, rect: onScreen)
        a.stackingLayout.place(3, at: .soleSlot(lane: 0))
        let first = TestWindow.new(id: 1, parent: b.rootTilingContainer, rect: onScreen)
        let second = TestWindow.new(id: 2, parent: b.rootTilingContainer, rect: onScreen)
        b.stackingLayout.place(1, at: .soleSlot(lane: 0))
        b.stackingLayout.place(2, at: .soleSlot(lane: 1))
        XCTAssertTrue(a.focusWorkspace())
        XCTAssertFalse(b.isVisible)

        let gate = Gate()
        first.beforeNextAxRead = { await gate.wait() }
        let stale = Task { @MainActor in try await layOutAndHideWorkspaces() }
        while !gate.isWaiting { await Task.yield() }

        XCTAssertTrue(b.focusWorkspace())
        try await layOutAndHideWorkspaces()
        gate.open()
        try await stale.value

        for window in [first, second] {
            XCTAssertFalse(window.isHiddenInCorner, "\(window)")
            let rect = try await window.getAxRect()
            let frame = try XCTUnwrap(rect)
            XCTAssertLessThan(frame.topLeftX, 1800, "\(window) was parked in the corner")
        }
        XCTAssertTrue(Window.get(byId: 3)?.isHiddenInCorner == true)
    }

    /// Nothing newer started: the pass hides as before.
    func testAPassNobodyOvertookHidesTheHiddenWorkspace() async throws {
        let a = Workspace.get(byName: "a")
        let b = Workspace.get(byName: "b")
        TestWindow.new(id: 3, parent: a.rootTilingContainer, rect: onScreen)
        a.stackingLayout.place(3, at: .soleSlot(lane: 0))
        let first = TestWindow.new(id: 1, parent: b.rootTilingContainer, rect: onScreen)
        b.stackingLayout.place(1, at: .soleSlot(lane: 0))
        XCTAssertTrue(a.focusWorkspace())

        try await layOutAndHideWorkspaces()

        XCTAssertTrue(first.isHiddenInCorner)
        XCTAssertFalse(layoutPassIsStale())
    }
}

/// Holds an AX read until the test opens it.
@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}
