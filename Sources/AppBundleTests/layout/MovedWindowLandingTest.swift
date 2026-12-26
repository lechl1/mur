@testable import AppBundle
import Common
import XCTest

/// A window moved to another workspace joins the column at its old index as
/// a row when its size hardly changes, else gets a column of its own.
@MainActor
final class MovedWindowLandingTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    /// Two equal columns on `name`, with `rows[i]` windows in column `i`,
    /// ids from `firstId` on.
    @discardableResult
    private func workspace(_ name: String, rows: [Int], firstId: UInt32) -> Workspace {
        let ws = Workspace.get(byName: name)
        var id = firstId
        for (lane, count) in rows.enumerated() {
            for slot in 0 ..< count {
                TestWindow.new(id: id, parent: ws.rootTilingContainer)
                ws.stackingLayout.place(id, at: .single(lane: lane, slot: slot))
                id += 1
            }
        }
        ws.stackingLayout.setLaneWeights(rows.map { _ in 1 / CGFloat(rows.count) }
            + Array(repeating: 0.4, count: ws.stackingLayout.shape.lanes - rows.count))
        return ws
    }

    private func move(_ id: WindowId, to ws: Workspace) {
        _ = moveWindowToWorkspace(Window.get(byId: id)!, ws, CmdIo(stdin: .emptyStdin), focusFollowsWindow: false, failIfNoop: false)
    }

    func testAHalfHeightRowJoinsTheSameColumnBelowTheRowAtItsIndex() {
        workspace("a", rows: [2, 1], firstId: 1) // 1, 2 | 3
        let b = workspace("b", rows: [2, 1], firstId: 10) // 10, 11 | 12
        // Window 1 is half the height; a third of it on b is 33% off.
        config.moveToWorkspaceSizeTolerance = 40
        move(1, to: b)
        let layout = b.stackingLayout
        assertEquals(layout.usedLanes.count, 2)
        assertEquals(layout.windows(in: layout.placements[10]!.lane0), [10, 1, 11])
    }

    func testARowAppendsWhenItsIndexIsPastTheColumn() {
        workspace("a", rows: [2, 1], firstId: 1)
        let b = workspace("b", rows: [1, 1], firstId: 10)
        move(2, to: b) // row 1 of a half-height pair; b's column 0 has one row
        let layout = b.stackingLayout
        assertEquals(layout.usedLanes.count, 2)
        assertEquals(layout.windows(in: layout.placements[10]!.lane0), [10, 2])
    }

    func testAWindowThatWouldHalveGetsAColumnOfItsOwn() {
        workspace("a", rows: [2, 1], firstId: 1)
        let b = workspace("b", rows: [1, 1], firstId: 10)
        move(3, to: b) // full height; as a row it would be half
        let layout = b.stackingLayout
        assertEquals(layout.usedLanes.count, 3)
        assertEquals(layout.placements[3]?.lane0, layout.usedLanes.last)
    }

    func testAnotherNumberOfColumnsGivesAColumnOfItsOwn() {
        workspace("a", rows: [2, 1], firstId: 1)
        let b = workspace("b", rows: [1, 1, 1], firstId: 10)
        move(2, to: b)
        let layout = b.stackingLayout
        assertEquals(layout.usedLanes.count, 4)
        assertEquals(layout.placements[2]?.lane0, layout.usedLanes.last)
    }

    /// The arrangement as a capture would record it, for windows 1, 2, …
    /// of `TestApp` by id.
    private func capture(_ workspaces: [String: [[WindowId]]]) {
        let live = workspaces.mapValues { lanes in
            lanes.map { ids in
                ArrangedColumn(width: 0.3, windows: ids.map { ArrangedWindow(appId: "test", title: "w\($0)", windowId: $0, pid: 1) })
            }
        }
        arrangementStore.update(live: live, ids: workspaces, restoring: false)
    }

    private func lanes(_ ws: Workspace) -> [[WindowId]] {
        ws.stackingLayout.usedLanes.map { ws.stackingLayout.windows(in: $0) }
    }

    func testAWindowMovedBackGoesWhereItWasAmongItsWindows() {
        let a = workspace("a", rows: [1, 1, 1], firstId: 1) // 1 | 2 | 3
        let b = workspace("b", rows: [1], firstId: 10)
        capture(["a": [[1], [2], [3]], "b": [[10]]])
        move(2, to: b)
        move(2, to: a)
        assertEquals(lanes(a), [[1], [2], [3]])
    }

    func testAWindowMovedBackAfterASaveGoesWhereItWas() {
        let a = workspace("a", rows: [2, 1], firstId: 1) // 1, 2 | 3
        let b = workspace("b", rows: [1], firstId: 10)
        capture(["a": [[1, 2], [3]], "b": [[10]]])
        move(1, to: b)
        // Saved while it is away: "a" keeps what it remembers.
        capture(["a": [[2], [3]], "b": [[10], [1]]])
        move(1, to: a)
        assertEquals(lanes(a), [[1, 2], [3]])
    }

    /// The reported bug: the left window, moved away and back, came back on
    /// the right. Nothing was saved since it got there (the sweep comes
    /// later, or skips its save), and the file said an older order.
    func testTheLeftWindowMovedBackIsLeftAgainWhateverTheFileSays() {
        let a = workspace("a", rows: [1, 1], firstId: 1) // 1 | 2
        let b = workspace("b", rows: [1], firstId: 10)
        capture(["a": [[2], [1]], "b": [[10]]]) // saved before the user swapped them
        move(1, to: b)
        move(1, to: a)
        assertEquals(lanes(a), [[1], [2]])
    }

    func testAWindowMovedBackWithNothingSavedGoesWhereItWas() {
        let a = workspace("a", rows: [2, 1], firstId: 1) // 1, 2 | 3
        let b = workspace("b", rows: [1], firstId: 10)
        move(2, to: b)
        move(2, to: a)
        assertEquals(lanes(a), [[1, 2], [3]])
    }

    func testAClosedWindowIsForgotten() {
        var visits = WorkspaceVisits()
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        visits.recordLeaving(1, workspace: "a", layout: layout)
        visits.recordLeaving(2, workspace: "a", layout: layout)
        assertEquals(visits.offsets(of: 1, on: "a"), [2: RelativeOffset(lanes: 1, slots: 0)])
        visits.forget(2)
        assertEquals(visits.offsets(of: 1, on: "a"), [:])
        assertEquals(visits.offsets(of: 2, on: "a"), nil)
    }

    private func run(_ command: String) async throws {
        _ = try await parseCommand(command).cmdOrDie.run(.defaultEnv, .emptyStdin)
    }

    /// The reported bug: moved by arrow keys (`stacking-move` over the
    /// edge) to the next workspace and back, a window came back at the
    /// edge it crossed, not where it had been.
    func testAWindowMovedByArrowKeysBackGoesWhereItWas() async throws {
        let a = workspace("a", rows: [1, 1], firstId: 1) // 1 | 2
        let b = workspace("b", rows: [1], firstId: 10)
        XCTAssertTrue(Window.get(byId: 1)!.focusWindow())
        try await run("stacking-move down") // to b, at its top edge
        XCTAssertEqual(lanes(b), [[1], [10]])
        try await run("stacking-move right") // a row of 10's column
        try await run("stacking-move right") // a column right of it
        XCTAssertEqual(lanes(b), [[10], [1]])
        try await run("stacking-move up") // back to a, from the right
        assertEquals(lanes(a), [[1], [2]])
    }

    /// It was on "a", but every window it remembers there has gone: no
    /// spot to resolve, so it lands as it did before there were any.
    func testAWindowWhoseWindowsAreAllGoneLandsAsBefore() {
        let a = workspace("a", rows: [1, 1], firstId: 1) // 1 | 2
        let b = workspace("b", rows: [1], firstId: 10)
        move(1, to: b)
        _ = a.stackingLayout.remove(2)
        TestWindow.new(id: 3, parent: a.rootTilingContainer)
        a.stackingLayout.place(3, at: .soleSlot(lane: 0))
        move(1, to: a)
        assertEquals(lanes(a), [[3], [1]]) // a column of its own after the others
    }

    func testAWindowNewToTheWorkspaceLandsAsBefore() {
        workspace("a", rows: [1, 1], firstId: 1)
        let b = workspace("b", rows: [1, 1, 1], firstId: 10)
        capture(["a": [[1], [2]], "b": [[10], [11], [12]]])
        move(1, to: b)
        assertEquals(lanes(b), [[10], [11], [12], [1]])
    }

    func testTolerance() {
        XCTAssertTrue(isWithinTolerance(120, of: 100, 0.25))
        XCTAssertTrue(isWithinTolerance(75, of: 100, 0.25))
        XCTAssertFalse(isWithinTolerance(50, of: 100, 0.25))
        XCTAssertFalse(isWithinTolerance(130, of: 100, 0.25))
        XCTAssertFalse(isWithinTolerance(100, of: 0, 0.25))
    }

    func testRowInsertionSlot() {
        assertEquals(rowInsertionSlot(row: 0, rows: 2), 1) // collides: below it
        assertEquals(rowInsertionSlot(row: 3, rows: 2), 2) // past the end: append
    }
}
