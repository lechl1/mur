@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("RelativePosition")
struct RelativePositionTest {
    private func o(_ lanes: Int, _ slots: Int = 0) -> RelativeOffset { RelativeOffset(lanes: lanes, slots: slots) }
    private func w(_ title: String) -> ArrangedWindow { ArrangedWindow(appId: "app", title: title) }
    private func col(_ windows: ArrangedWindow...) -> ArrangedColumn { ArrangedColumn(width: 0.4, windows: windows) }

    // MARK: scoring

    @Test func nothingKnownPlacesNothing() {
        #expect(RelativePosition.bestPlacement([[nil], [nil]]) == nil)
        #expect(RelativePosition.bestPlacement([]) == nil)
    }

    @Test func aColumnGoesBetweenTheWindowsOnEitherSide() {
        // a was on its left, c two columns right (b between them is gone).
        #expect(RelativePosition.bestPlacement([[o(-1)], [o(2)]]) == .newLane(at: 1))
    }

    @Test func aColumnGoesLeftOfAWindowThatWasOnItsRight() {
        // Not right of the only window there: that's where the old
        // nearest-neighbour rule fell back to.
        #expect(RelativePosition.bestPlacement([[o(1)]]) == .newLane(at: 0))
    }

    @Test func aRowGoesAboveTheWindowThatWasBelowIt() {
        #expect(RelativePosition.bestPlacement([[o(0, 1)], [o(1)]]) == .join(lane: 0, slot: 0))
        #expect(RelativePosition.bestPlacement([[o(0, -2), o(0, -1), o(0, 1)]]) == .join(lane: 0, slot: 2))
    }

    @Test func theMajorityOfTheWindowsWins() {
        // Two windows say it sits right of them, one (moved since) left.
        #expect(RelativePosition.bestPlacement([[o(-2)], [o(-1)], [o(-3)]]) == .newLane(at: 3))
        #expect(RelativePosition.bestPlacement([[o(-1)], [o(1)], [o(-2)]]) == .newLane(at: 1))
    }

    @Test func offsetsAreRecordedForEveryPair() {
        let all = RelativePosition.offsets([["a", "b"], ["c"], ["d"]])
        #expect(all["a"]?["b"] == o(0, 1))
        #expect(all["b"]?["a"] == o(0, -1))
        #expect(all["a"]?["c"] == o(1))
        #expect(all["a"]?["d"] == o(2))
        #expect(all["d"]?["b"] == o(-2))
        #expect(all["a"]?["a"] == nil)
    }

    // MARK: the arrangement records and uses them

    @Test func eachSaveRecordsWhereEveryOtherWindowIs() {
        let merged = Arrangement.merge(saved: [], live: [col(w("a"), w("b")), col(w("c")), col(w("d"))]).columns
        let a = merged[0].windows[0], b = merged[0].windows[1], c = merged[1].windows[0], d = merged[2].windows[0]
        #expect(a.offset(to: b) == o(0, 1))
        #expect(b.offset(to: d) == o(2))
        #expect(d.offset(to: a) == o(-2))
        #expect(c.offset(to: b) == o(-1))
    }

    /// The reported bug: a window came back beside its nearest saved
    /// neighbour even when the others said otherwise. x was right of a and
    /// b, left of c. a has since moved right of b: x goes right of both,
    /// not between b and a.
    @Test func aGhostGoesWhereAllTheOthersSayNotBesideOne() {
        var saved = Arrangement.merge(saved: [], live: [col(w("a")), col(w("b")), col(w("x")), col(w("c"))]).columns
        // x closes while the user moves a right of b.
        saved = Arrangement.merge(saved: saved, live: [col(w("b")), col(w("a")), col(w("c"))]).columns
        #expect(saved.map { $0.windows.map(\.title) } == [["b"], ["a"], ["x"], ["c"]])
    }

    @Test func aGhostRowGoesBackIntoItsColumnWhereverThatMoved() {
        var saved = Arrangement.merge(saved: [], live: [col(w("a")), col(w("b"), w("x"), w("y"))]).columns
        // x closes; the column moves left of a.
        saved = Arrangement.merge(saved: saved, live: [col(w("b"), w("y")), col(w("a"))]).columns
        #expect(saved.map { $0.windows.map(\.title) } == [["b", "x", "y"], ["a"]])
    }

    @Test func keysAndOffsetsSurviveTheFile() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-rel-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        store.update(live: ["1": [col(w("a")), col(w("b"))]], ids: ["1": [[1], [2]]], restoring: false)
        let reloaded = ArrangementStore(url: url)
        let cols = reloaded.workspaces["1"]!
        #expect(cols[0].windows[0].offset(to: cols[1].windows[0]) == o(1))
        #expect(reloaded.claim(w("b"))?.entry?.key == cols[1].windows[0].key)
        // By window id, as the restore sees the windows on screen.
        let a = store.workspaces["1"]![0].windows[0]
        #expect(store.relativeToPlaced(a, workspace: "1", isPlaced: { _ in true }) == [2: o(1)])
    }

    @Test func anOldFileGetsKeysOnLoad() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-rel-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"version":1,"workspaces":{"1":[{"width":0.4,"windows":[{"appId":"app","title":"a"}]}]}}"#.utf8)
            .write(to: url)
        let store = ArrangementStore(url: url)
        #expect(store.workspaces["1"]?[0].windows[0].key != nil)
    }

    // MARK: every workspace a window has been on keeps its entry

    private func win(_ title: String, _ id: WindowId) -> ArrangedWindow {
        ArrangedWindow(appId: "app", title: title, windowId: id, pid: 7)
    }

    @Test func aWindowMovedAwayKeepsItsEntryWithWhatItRemembers() {
        let saved = Arrangement.merge(saved: [], live: [col(win("a", 1)), col(win("x", 9)), col(win("c", 3))]).columns
        // x moves to another workspace.
        let merged = Arrangement.merge(saved: saved, live: [col(win("a", 1)), col(win("c", 3))], heldElsewhere: [win("x", 9)]).columns
        #expect(merged.map { $0.windows.map(\.title) } == [["a"], ["x"], ["c"]])
        let x = merged[1].windows[0]
        #expect(x.isAway)
        #expect(x.offset(to: merged[0].windows[0]) == o(-1))
        #expect(x.offset(to: merged[2].windows[0]) == o(1))
    }

    @Test func anAwayEntryStaysWhileItsWindowIsOpenAndGoesWhenItCloses() {
        let saved = Arrangement.merge(saved: [], live: [col(win("a", 1)), col(win("x", 9))]).columns
        let away = Arrangement.merge(saved: saved, live: [col(win("a", 1))], heldElsewhere: [win("x", 9)]).columns
        // Open but on no screen (minimized on the other workspace).
        let kept = Arrangement.merge(saved: away, live: [col(win("a", 1))], isOpen: { $0 == 9 }).columns
        #expect(kept.flatMap(\.windows).contains { $0.title == "x" && $0.isAway })
        // Closed: not a ghost here, its own workspace has that.
        let gone = Arrangement.merge(saved: away, live: [col(win("a", 1))]).columns
        #expect(gone.map { $0.windows.map(\.title) } == [["a"]])
    }

    @Test func aWindowBackFromAwayTakesItsOwnEntry() {
        let saved = Arrangement.merge(saved: [], live: [col(win("a", 1)), col(win("x", 9))]).columns
        let key = saved[1].windows[0].key
        let away = Arrangement.merge(saved: saved, live: [col(win("a", 1))], heldElsewhere: [win("x renamed", 9)]).columns
        let back = Arrangement.merge(saved: away, live: [col(win("a", 1)), col(win("x renamed", 9))]).columns
        #expect(back.flatMap(\.windows).count == 2)
        #expect(back[1].windows[0].key == key)
        #expect(!back[1].windows[0].isAway)
    }

    @Test func noOtherWindowTakesAnAwayEntry() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-rel-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        store.update(live: ["1": [col(win("a", 1)), col(win("x", 9))]], ids: ["1": [[1], [9]]], restoring: false)
        store.update(
            live: ["1": [col(win("a", 1))], "2": [col(win("x", 9))]],
            ids: ["1": [[1]], "2": [[9]]], restoring: false,
        )
        #expect(store.workspaces["1"]!.flatMap(\.windows).contains { $0.title == "x" && $0.isAway })
        // Another window of the app: no ghost to take, nothing to claim there.
        #expect(store.takeGhostCell(appId: "app", workspace: "1", windowId: 20, isPlaced: { _ in true }) == nil)
        #expect(store.ghostCount(appId: "app", isPlaced: { _ in true }) == 0)
        #expect(store.claimAll([win("x", 9)])[0]?.workspace == "2")
        #expect(Arrangement.match(saved: store.workspaces["1"]!, live: [w("other")]).values.allSatisfy {
            !store.workspaces["1"]![$0.column].windows[$0.row].isAway
        })
        // Moving it back: where it was among the windows of "1".
        #expect(store.relativeOfWindow(9, pid: 7, on: "1", isPlaced: { _ in true }) == [1: o(-1)])
        #expect(store.relativeOfWindow(9, pid: 8, on: "1", isPlaced: { _ in true }) == nil)
    }

    // MARK: the layout places by them

    @Test func placeRelativeOpensAColumnLeftOfTheWindowsItWasLeftOf() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        #expect(layout.placeRelative(9, [1: o(1), 2: o(2)], laneWeight: 0.3, stripTotal: nil))
        #expect(layout.placements[9] == .soleSlot(lane: 0))
        #expect(layout.placements[1] == .soleSlot(lane: 1))
        #expect(layout.placements[2] == .soleSlot(lane: 2))
        #expect(!layout.placeRelative(8, [77: o(1)], laneWeight: 0.3, stripTotal: nil))
    }

    @Test func placeRelativeJoinsAColumnAboveTheRowThatWasBelow() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        #expect(layout.placeRelative(9, [1: o(-1), 2: o(0, 1)], laneWeight: 0.3, stripTotal: nil))
        #expect(layout.placements[9] == .single(lane: 1, slot: 0))
        #expect(layout.placements[2] == .single(lane: 1, slot: 1))
    }

    /// A parked window's neighbours beyond the nearest count too: its
    /// nearest left column is gone right of it, the one beyond still left.
    @Test func placeBesideUsesEveryWindowAroundIt() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(3, at: .soleSlot(lane: 2))
        // Was [3] [2] [9] [1]: 2 the nearest on its left, 3 beyond it.
        let cell = StackingLayout.ParkedCell(above: [], below: [], left: [[2], [3]], right: [[1]], laneWeight: 0.3, stripTotal: nil)
        #expect(layout.placeBeside(9, cell))
        // Now [1] [2] [3]. Beside 2 alone it went between 2 and 3; 2 and 3
        // both said left, 1 (moved) right: after 3.
        #expect(layout.placements[9] == .soleSlot(lane: 3))
    }

    @MainActor @Test func aRestoredWindowGoesLeftOfAWindowAlreadyThere() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        let entry = ArrangedWindow(appId: "app", title: "x")
        placeRestoredGroup(
            [RestoredWindow(id: 9, lane: 3, slot: 0, entry: entry, width: 0.4)],
            in: layout,
            relativeToPlaced: { _ in [1: RelativeOffset(lanes: 1, slots: 0)] },
        )
        #expect(layout.placements[9] == .soleSlot(lane: 0))
        #expect(layout.placements[1] == .soleSlot(lane: 1))
    }

    @MainActor @Test func aRestoredGroupKeepsItsSavedColumnsAndRows() {
        let layout = StackingLayout(shape: .landscapeDefault)
        placeRestoredGroup(
            [
                RestoredWindow(id: 3, lane: 5, slot: 0, entry: nil, width: nil),
                RestoredWindow(id: 2, lane: 2, slot: 1, entry: nil, width: nil),
                RestoredWindow(id: 1, lane: 2, slot: 0, entry: nil, width: nil),
            ],
            in: layout,
            relativeToPlaced: { _ in [:] },
        )
        #expect(layout.placements[1] == .single(lane: 0, slot: 0))
        #expect(layout.placements[2] == .single(lane: 0, slot: 1))
        #expect(layout.placements[3] == .soleSlot(lane: 1))
    }
}
