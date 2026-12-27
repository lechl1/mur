@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("Arrangement")
struct ArrangementTest {
    private func w(_ title: String, _ app: String = "app") -> ArrangedWindow { ArrangedWindow(appId: app, title: title) }
    private func col(_ windows: ArrangedWindow...) -> ArrangedColumn { ArrangedColumn(width: 0.4, windows: windows) }

    /// The reported bug: creeper sits under a terminal, the app restarts,
    /// and the saved arrangement must keep its spot while it's gone.
    @Test func closedWindowStaysBesideItsNeighbours() {
        let creeper = w("creeper", "lab.home.creeper")
        let saved = [col(w("a")), col(w("b"), creeper), col(w("c"))]
        let live = [col(w("a")), col(w("b")), col(w("c"))]
        #expect(Arrangement.merge(saved: saved, live: live).columns == saved)
    }

    @Test func closedColumnStaysBetweenItsNeighbours() {
        let saved = [col(w("a")), col(w("x", "other")), col(w("c"))]
        let live = [col(w("a")), col(w("c"))]
        #expect(Arrangement.merge(saved: saved, live: live).columns.map { $0.windows } == [[w("a")], [w("x", "other")], [w("c")]])
    }

    @Test func liveOrderWinsOverTheSavedOne() {
        // The user swapped two columns: the live screen is the truth.
        let saved = [col(w("a")), col(w("b"))]
        let live = [col(w("b")), col(w("a"))]
        #expect(Arrangement.merge(saved: saved, live: live).columns == live)
    }

    @Test func renamedWindowIsNotAlsoAGhost() {
        // A browser whose title changed is the same window, not a new one
        // plus a ghost of the old.
        let saved = [col(w("tab 1", "brave")), col(w("a"))]
        let live = [col(w("tab 2", "brave")), col(w("a"))]
        #expect(Arrangement.merge(saved: saved, live: live).columns == live)
    }

    @Test func windowMovedToAnotherWorkspaceIsNoGhostHere() {
        let saved = [col(w("a")), col(w("b"))]
        let live = [col(w("a"))]
        let merged = Arrangement.merge(saved: saved, live: live, heldElsewhere: [w("b")])
        #expect(merged.columns == live)
    }

    @Test func ghostCellDescribesTheLiveNeighbours() {
        let creeper = w("creeper", "lab.home.creeper")
        let columns = [col(w("a")), col(w("b"), creeper), col(w("c"))]
        let ids: [Arrangement.Path: WindowId] = [
            .init(column: 0, row: 0): 1, .init(column: 1, row: 0): 2, .init(column: 2, row: 0): 3,
        ]
        let found = Arrangement.ghostCell(appId: "lab.home.creeper", in: columns, windowAt: { ids[$0] })
        #expect(found?.path == .init(column: 1, row: 1))
        #expect(found?.cell.above == [2])
        #expect(found?.cell.left == [[1]])
        #expect(found?.cell.right == [[3]])
        #expect(Arrangement.ghostCell(appId: "nope", in: columns, windowAt: { ids[$0] }) == nil)
    }

    /// The reported bug: the filemanager, reinstalled, came back every time
    /// into column 0, where an old untitled window of it had once been,
    /// not under creeper, where its window had been a moment before.
    @Test func reinstalledAppTakesTheGhostClosedLast() {
        let fm = "lab.home.filemanager"
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        // The untitled one closed long ago; the titled one under creeper now.
        let old = Arrangement.merge(saved: [], live: [col(w("x")), col(w("", fm))]).columns
        let stale = Arrangement.merge(saved: old, live: [col(w("x"))], now: t0).columns
        #expect(stale.flatMap(\.windows).contains { $0.appId == fm && $0.closedAt == t0 })
        // Saved before untitled ghosts were dropped: one sits in column 0.
        var columns = [col(w("x")), col(w("creeper", "lab.home.creeper"), w("filemanager", fm))]
        columns.insert(col(stale[1].windows[0]), at: 0)
        let ids: [Arrangement.Path: WindowId] = [.init(column: 1, row: 0): 1, .init(column: 2, row: 0): 2]
        let closed = Arrangement.merge(saved: columns, live: [col(w("x")), col(w("creeper", "lab.home.creeper"))], now: t0 + 60)
        // The untitled ghost goes: the app has a titled entry here.
        #expect(!closed.columns.flatMap(\.windows).contains { $0.appId == fm && $0.title.isEmpty })
        #expect(closed.columns.flatMap(\.windows).first { $0.appId == fm }?.closedAt == t0 + 60)

        // A file saved before then still has both: the one closed last wins,
        // with no title to go by; an undated one loses to a dated one.
        var dated = columns
        dated[2].windows[1].closedAt = t0 + 60
        let found = Arrangement.ghostCell(appId: fm, in: dated, windowAt: { ids[$0] })
        #expect(found?.path == .init(column: 2, row: 1))
        #expect(found?.cell.above == [2])
        // Its title, when known, wins over the date.
        var titled = columns
        titled[0].windows[0].closedAt = t0 + 120
        #expect(Arrangement.ghostCell(appId: fm, title: "filemanager", in: titled, windowAt: { ids[$0] })?.path == .init(column: 2, row: 1))
        #expect(Arrangement.ghostCell(appId: fm, in: titled, windowAt: { ids[$0] })?.path == .init(column: 0, row: 0))
        // No dates, no title: the first, as before.
        #expect(Arrangement.ghostCell(appId: fm, in: columns, windowAt: { ids[$0] })?.path == .init(column: 0, row: 0))
    }

    @Test func anUntitledGhostStaysWhenItIsAllTheAppHas() {
        // A Brave web app's window has no title: its ghost is its only spot.
        let pwa = "com.brave.Browser.app.x"
        let merged = Arrangement.merge(saved: [col(w("a")), col(w("", pwa))], live: [col(w("a"))]).columns
        #expect(merged.flatMap(\.windows).contains { $0.appId == pwa })
    }

    @Test func reopenedWindowLandsInItsOldSpot() {
        // Terminals in three columns, creeper was under the middle one and
        // its app restarted: the new window goes back there.
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .soleSlot(lane: 1))
        layout.place(3, at: .soleSlot(lane: 2))
        let creeper = w("creeper", "lab.home.creeper")
        let columns = [col(w("a")), col(w("b"), creeper), col(w("c"))]
        let ids: [Arrangement.Path: WindowId] = [
            .init(column: 0, row: 0): 1, .init(column: 1, row: 0): 2, .init(column: 2, row: 0): 3,
        ]
        let cell = Arrangement.ghostCell(appId: "lab.home.creeper", in: columns, windowAt: { ids[$0] })!.cell
        #expect(layout.placeBeside(9, cell))
        #expect(layout.placements[9] == .single(lane: 1, slot: 1))
    }

    @Test func storeClaimsByIdentityThenCwdThenApp() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        let t1 = ArrangedWindow(appId: "term", title: "one", cwd: "/a")
        let t2 = ArrangedWindow(appId: "term", title: "two", cwd: "/b")
        store.update(live: ["2": [col(t1), col(t2)], "1": [col(w("x"))]], ids: ["2": [[1], [2]], "1": [[3]]], restoring: false)
        let reloaded = ArrangementStore(url: url)
        // Same cwd, title changed: still that terminal's spot.
        let a = reloaded.claim(ArrangedWindow(appId: "term", title: "renamed", cwd: "/b"))
        #expect(a?.workspace == "2")
        #expect(a?.path == .init(column: 1, row: 0))
        #expect(a?.isAppGuess == false)
        // Each entry is handed out once.
        let b = reloaded.claim(ArrangedWindow(appId: "term", title: "zzz", cwd: "/zzz"))
        #expect(b?.path == .init(column: 0, row: 0))
        #expect(b?.isAppGuess == true)
        #expect(reloaded.claim(ArrangedWindow(appId: "term", title: "more")) == nil)
    }

    /// The reported bug: two Brave windows, on 2 and 6. After a restart the
    /// one from 6 had a new tab title, was claimed first, and took 2's entry
    /// as its app guess; 2's window then guessed 6. Exact matches go first.
    @Test func anExactMatchIsNeverTakenByAnotherWindowsGuess() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        store.update(
            live: ["2": [col(w("Mail - Brave", "brave"))], "6": [col(w("Docs - Brave", "brave"))]],
            ids: ["2": [[1]], "6": [[2]]],
            restoring: false,
        )
        let reloaded = ArrangementStore(url: url)
        let claims = reloaded.claimAll([w("New Tab - Brave", "brave"), w("Mail - Brave", "brave")])
        #expect(claims[0]?.workspace == "6")
        #expect(claims[0]?.isAppGuess == true)
        #expect(claims[1]?.workspace == "2")
        #expect(claims[1]?.isAppGuess == false)
    }

    /// A guess takes the most alike title, not the first workspace's.
    @Test func aGuessTakesTheMostAlikeTitle() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        store.update(
            live: [
                "2": [col(w("Mail - Brave", "brave"))],
                "6": [col(w("Linux Weekly News - YouTube - Brave", "brave"))],
            ],
            ids: ["2": [[1]], "6": [[2]]],
            restoring: false,
        )
        let reloaded = ArrangementStore(url: url)
        let claim = reloaded.claim(w("(1) Linux Weekly News - YouTube - Video playing in picture-in-picture mode - Brave", "brave"))
        #expect(claim?.workspace == "6")
    }

    @Test func bestTitleMatchIgnoresWordsEveryCandidateHas() {
        #expect(Arrangement.bestTitleMatch("Foo - Brave", among: ["New Tab - Brave", "Foo bar baz qux - Brave"]) == 1)
        #expect(Arrangement.bestTitleMatch("Zed - Brave", among: ["New Tab - Brave", "Mail - Brave"]) == nil)
        #expect(Arrangement.bestTitleMatch("", among: ["a"]) == nil)
    }

    private func store() -> (ArrangementStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        return (ArrangementStore(url: url), url)
    }

    /// mur restarted, the app didn't: the window with the same pid and
    /// window id is that window, whatever its title has become.
    @Test func theSameWindowIsMatchedByItsIdsBeforeAnything() {
        let (store, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        var a = ArrangedWindow(appId: "term", title: "one", cwd: "/r", windowId: 10, pid: 7, live: true)
        var b = ArrangedWindow(appId: "term", title: "two", cwd: "/r", windowId: 11, pid: 7, live: true)
        store.update(live: ["6": [col(a, b)], "2": [col(w("x"))]], ids: ["6": [[10, 11]], "2": [[3]]], restoring: false)
        let reloaded = ArrangementStore(url: url)
        // Both retitled; b's new title is a's old one.
        a = ArrangedWindow(appId: "term", title: "zzz", cwd: "/r", windowId: 10, pid: 7)
        b = ArrangedWindow(appId: "term", title: "one", cwd: "/r", windowId: 11, pid: 7)
        let claims = reloaded.claimAll([a, b])
        #expect(claims[0]?.path == .init(column: 0, row: 0))
        #expect(claims[1]?.path == .init(column: 0, row: 1))
        // A recycled id in another app's process is no match.
        #expect(!ArrangedWindow(appId: "term", title: "", windowId: 10, pid: 8).isSameWindow(as: a))
    }

    /// The reported bug: two terminals in one repo, rows of one column,
    /// came back as two columns, each taking a ghost of that cwd elsewhere.
    @Test func entriesOpenAtTheLastSaveComeBeforeGhosts() {
        let (store, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let ghost = ArrangedWindow(appId: "term", title: "old", cwd: "/r")
        let t1 = ArrangedWindow(appId: "term", title: "Add performer", cwd: "/r")
        let t2 = ArrangedWindow(appId: "term", title: "Consolidate apps", cwd: "/r")
        store.update(live: ["6": [col(ghost), col(w("b")), col(t1, t2)]], ids: ["6": [[1], [2], [3, 4]]], restoring: false)
        // The "old" terminal closes: it stays as a ghost, in front.
        store.update(live: ["6": [col(w("b")), col(t1, t2)]], ids: ["6": [[2], [3, 4]]], restoring: false)
        #expect(store.workspaces["6"]?.flatMap(\.windows).first(where: { $0 == ghost })?.live == false)
        let reloaded = ArrangementStore(url: url)
        let claims = reloaded.claimAll([
            ArrangedWindow(appId: "term", title: "Consolidate web apps", cwd: "/r"),
            ArrangedWindow(appId: "term", title: "Add performer dialog", cwd: "/r"),
        ])
        let column = reloaded.workspaces["6"]!.firstIndex { $0.windows.contains(t1) }
        #expect(claims[0]?.path == .init(column: column!, row: 1))
        #expect(claims[1]?.path == .init(column: column!, row: 0))
    }

    /// The reported bug: two claude terminals in one repo, rows of one
    /// column, relaunched after a reboot. Both are titled "Claude Code" at
    /// first, so only their conversations tell which row is whose.
    @Test func aTerminalTakesTheRowOfItsConversation() {
        let (store, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        var top = ArrangedWindow(appId: "term", title: "Card overlay", cwd: "/r", live: true)
        top.claudeSession = "s-top"
        var bottom = ArrangedWindow(appId: "term", title: "Shared status line", cwd: "/r", live: true)
        bottom.claudeSession = "s-bottom"
        store.update(live: ["6": [col(w("b")), col(top, bottom)]], ids: ["6": [[1], [2, 3]]], restoring: false)
        let reloaded = ArrangementStore(url: url)
        var first = ArrangedWindow(appId: "term", title: "Claude Code", cwd: "/r")
        first.claudeSession = "s-bottom"
        var second = ArrangedWindow(appId: "term", title: "Claude Code", cwd: "/r")
        second.claudeSession = "s-top"
        let claims = reloaded.claimAll([first, second])
        #expect(claims[0]?.path == .init(column: 1, row: 1))
        #expect(claims[1]?.path == .init(column: 1, row: 0))
        #expect(claims.allSatisfy { $0?.isAppGuess == false })
    }

    @Test func aClaimHandsBackTheRowsHeight() {
        let (store, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        var top = w("top")
        top.height = 0.25
        var bottom = w("bottom")
        bottom.height = 1.75
        store.update(live: ["2": [col(top, bottom)]], ids: ["2": [[1, 2]]], restoring: false)
        let reloaded = ArrangementStore(url: url)
        #expect(reloaded.claim(w("bottom"))?.height == 1.75)
        #expect(reloaded.claim(w("top"))?.height == 0.25)
    }

    /// mur's restart used to reset every column to the default width: the
    /// restore now gets back the width the column was saved with.
    @Test func claimHandsBackTheColumnsWidth() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        let wide = ArrangedColumn(width: 0.7, windows: [w("creeper", "lab.home.creeper")])
        store.update(live: ["4": [col(w("a")), wide]], ids: ["4": [[1], [2]]], restoring: false)
        let reloaded = ArrangementStore(url: url)
        #expect(reloaded.claim(w("creeper", "lab.home.creeper"))?.width == 0.7)
        #expect(reloaded.claim(w("a"))?.width == 0.4)
    }

    /// depot quits an app to replace it and reopens it: each window goes
    /// back to the workspace its ghost is on, found by its title.
    @Test func aRelaunchedWindowFindsItsWorkspaceByTitle() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        store.update(
            live: ["2": [col(w("inbox", "mail"))], "5": [col(w("drafts", "mail"), w("x"))]],
            ids: ["2": [[1]], "5": [[2, 3]]],
            restoring: false,
        )
        // The app quit: windows 1 and 2 are gone, 3 is still placed.
        let live: (WindowId) -> Bool = { $0 == 3 }
        #expect(store.ghostWorkspace(appId: "mail", title: "drafts", isPlaced: live) == "5")
        #expect(store.ghostWorkspace(appId: "mail", title: "inbox", isPlaced: live) == "2")
        // No title yet and ghosts on two workspaces: nothing to go by.
        #expect(store.ghostWorkspace(appId: "mail", title: "", isPlaced: live) == nil)
        // A window that is still open is no ghost.
        #expect(store.ghostWorkspace(appId: "app", title: "x", isPlaced: live) == nil)
        // A fresh launch waits for as many windows as the app has ghosts.
        #expect(store.ghostCount(appId: "mail", isPlaced: live) == 2)
        #expect(store.ghostCount(appId: "app", isPlaced: live) == 0)
    }

    @Test func aRelaunchedAppWithItsGhostsOnOneWorkspaceGoesThere() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        store.update(live: ["3": [col(w("Spotify Premium", "spotify"))]], ids: ["3": [[1]]], restoring: false)
        #expect(store.ghostWorkspace(appId: "spotify", title: "", isPlaced: { _ in false }) == "3")
        #expect(store.ghostWorkspace(appId: "spotify", title: "renamed", isPlaced: { _ in false }) == "3")
    }
}

@Suite("RelaunchedApps")
@MainActor
struct RelaunchedAppsTest {
    @Test func onlyAnAppThatJustQuitIsARelaunch() {
        var apps = RelaunchedApps()
        let quit = Date(timeIntervalSince1970: 1_000_000)
        #expect(!apps.isRelaunch("mail", at: quit))
        apps.noteTerminated("mail", at: quit)
        #expect(apps.isRelaunch("mail", at: quit.addingTimeInterval(30)))
        #expect(!apps.isRelaunch("mail", at: quit.addingTimeInterval(RelaunchedApps.relaunchWindow + 1)))
        #expect(!apps.isRelaunch("other", at: quit.addingTimeInterval(30)))
    }

    /// An app started a moment ago goes back to its ghosts however long ago
    /// it quit: creeper, reopened 14 minutes after it quit on workspace 6,
    /// opened on the focused workspace.
    @Test func anAppStartedAMomentAgoIsAFreshLaunch() {
        let launch = Date(timeIntervalSince1970: 1_000_000)
        #expect(RelaunchedApps.isFreshLaunch(launch, at: launch.addingTimeInterval(5)))
        #expect(!RelaunchedApps.isFreshLaunch(launch, at: launch.addingTimeInterval(RelaunchedApps.freshLaunchSpan + 1)))
        #expect(!RelaunchedApps.isFreshLaunch(nil, at: launch))
    }
}

@Suite("ArrangementOpenEntries")
@MainActor
struct ArrangementOpenEntriesTest {
    /// What a restore waits for (`expectedWindowCount`): the app's windows
    /// open at the last save, not its ghosts nor other apps' windows.
    @Test func countsOnlyTheAppsOpenEntries() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-arr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ArrangementStore(url: url)
        let t1 = ArrangedWindow(appId: "term", title: "one", cwd: "/a")
        let t2 = ArrangedWindow(appId: "term", title: "two", cwd: "/b")
        let x = ArrangedWindow(appId: "other", title: "x")
        store.update(live: ["2": [ArrangedColumn(width: 0.4, windows: [t1]), ArrangedColumn(width: 0.4, windows: [t2])], "1": [ArrangedColumn(width: 0.4, windows: [x])]], ids: ["2": [[1], [2]], "1": [[3]]], restoring: false)
        #expect(store.openEntryCount(appId: "term") == 2)
        // t2 closes: it stays as a ghost, which no restore waits for.
        store.update(live: ["2": [ArrangedColumn(width: 0.4, windows: [t1])], "1": [ArrangedColumn(width: 0.4, windows: [x])]], ids: ["2": [[1]], "1": [[3]]], restoring: false)
        #expect(store.openEntryCount(appId: "term") == 1)
        #expect(store.openEntryCount(appId: "other") == 1)
        #expect(store.openEntryCount(appId: "none") == 0)
    }
}
