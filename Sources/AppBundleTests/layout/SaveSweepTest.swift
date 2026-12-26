@testable import AppBundle
import Common
import Foundation
import XCTest

/// A save sweep reads every window once, and a slow app can't hold it.
/// Each part of the sweep (window memory, arrangement, terminal sessions)
/// used to read every title again, with no deadline: a hung app held the
/// sweep, and quitting waits for the sweep before it brings the hidden
/// windows back.
@MainActor
final class SaveSweepTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    private struct Stores {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mur-sweep-\(UUID().uuidString)")
        let arrangement: ArrangementStore
        let terminals: TerminalSessionStore
        let memoryStore: WindowMemory

        @MainActor init() {
            arrangement = ArrangementStore(url: dir.appendingPathComponent("arrangement.json"))
            terminals = TerminalSessionStore(url: dir.appendingPathComponent("terminals.json"))
            memoryStore = WindowMemory(storeURL: dir.appendingPathComponent("memory.json"))
        }

        @MainActor func sweep(readDeadline: UInt64 = saveSweepAppDeadline) async {
            await persistWindowStateNow(memory: memoryStore, arrangement: arrangement, terminals: terminals, readDeadline: readDeadline)
        }

        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    /// Two columns on workspace "a": windows 1 and 2.
    private func twoColumns() -> (TestWindow, TestWindow) {
        let a = Workspace.get(byName: "a")
        let w1 = TestWindow.new(id: 1, parent: a.rootTilingContainer)
        let w2 = TestWindow.new(id: 2, parent: a.rootTilingContainer)
        a.stackingLayout.place(1, at: .soleSlot(lane: 0))
        a.stackingLayout.place(2, at: .soleSlot(lane: 1))
        return (w1, w2)
    }

    /// The titles the window memory has a cell for, on workspace "a".
    private func savedTitles(_ stores: Stores, among titles: [String]) -> [String] {
        let shape = Workspace.get(byName: "a").stackingLayout.shape
        return titles.filter { stores.memoryStore.recall(appId: TestApp.shared.rawAppBundleId ?? "", title: $0, shape: shape) != nil }
    }

    func testEachTitleIsReadOncePerSweep() async {
        let stores = Stores()
        defer { stores.remove() }
        let (w1, w2) = twoColumns()
        await stores.sweep()
        XCTAssertEqual(w1.titleReads, 1)
        XCTAssertEqual(w2.titleReads, 1)
        XCTAssertEqual(savedTitles(stores, among: ["TestWindow(1)", "TestWindow(2)"]), ["TestWindow(1)", "TestWindow(2)"])
    }

    /// An app holding every read for 30s: the sweep goes on at its
    /// deadline, saving the windows under the titles mur read last.
    func testASlowAppDoesNotHoldTheSweep() async {
        let stores = Stores()
        defer { stores.remove() }
        _ = twoColumns()
        lastKnownWindowTitles[1] = "Known one"
        lastKnownWindowTitles[2] = "Known two"
        defer { lastKnownWindowTitles = [:] }
        FakeWindowSystem.shared.updateApp(TestApp.shared.pid) { $0.answerDelay = .seconds(30) }
        let start = Date.now
        await stores.sweep(readDeadline: 200_000_000)
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 5)
        XCTAssertEqual(savedTitles(stores, among: ["Known one", "Known two", "", "TestWindow(1)"]), ["Known one", "Known two"])
    }

    /// Never read and the app doesn't answer: left out, never saved under "".
    func testAWindowWithNoTitleKnownIsNotSavedBlank() async {
        let stores = Stores()
        defer { stores.remove() }
        _ = twoColumns()
        lastKnownWindowTitles[1] = "Known one"
        defer { lastKnownWindowTitles = [:] }
        FakeWindowSystem.shared.updateApp(TestApp.shared.pid) { $0.answerDelay = .seconds(30) }
        await stores.sweep(readDeadline: 200_000_000)
        XCTAssertEqual(savedTitles(stores, among: ["Known one", "", "TestWindow(2)"]), ["Known one"])
    }

    // MARK: every move and resize is saved at once, without asking any app

    private func savedColumns(_ stores: Stores) -> [[WindowId?]] {
        (stores.arrangement.workspaces["a"] ?? []).map { $0.windows.filter { $0.live != false }.map(\.windowId) }
    }

    func testAMoveIsSavedWithoutReadingATitle() async {
        setRestoreModeOverForTests(true)
        let stores = Stores()
        defer { stores.remove() }
        let (w1, w2) = twoColumns()
        await stores.sweep()
        XCTAssertEqual(savedColumns(stores), [[1], [2]])
        // The user swaps them.
        let layout = Workspace.get(byName: "a").stackingLayout
        _ = layout.remove(1)
        layout.place(1, at: .soleSlot(lane: 1))
        XCTAssertTrue(persistLayoutNow(memory: stores.memoryStore, arrangement: stores.arrangement))
        XCTAssertEqual(savedColumns(stores), [[2], [1]])
        XCTAssertEqual(w1.titleReads, 1)
        XCTAssertEqual(w2.titleReads, 1)
    }

    func testNothingIsSavedBeforeTheFirstSweep() {
        let stores = Stores()
        defer { stores.remove() }
        _ = twoColumns()
        XCTAssertFalse(persistLayoutNow(memory: stores.memoryStore, arrangement: stores.arrangement))
        XCTAssertEqual(stores.arrangement.entryCount, 0)
    }

    /// Every move saves: a save that changes nothing writes nothing.
    func testAnUnchangedArrangementIsNotRewritten() async {
        setRestoreModeOverForTests(true)
        let stores = Stores()
        defer { stores.remove() }
        _ = twoColumns()
        await stores.sweep()
        let file = stores.dir.appendingPathComponent("arrangement.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try? FileManager.default.removeItem(at: file)
        persistLayoutNow(memory: stores.memoryStore, arrangement: stores.arrangement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
