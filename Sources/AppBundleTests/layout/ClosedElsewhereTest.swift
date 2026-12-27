@testable import AppBundle
import Common
import CoreGraphics
import Foundation
import Testing

@Suite("ClosedElsewhere")
@MainActor
struct ClosedElsewhereTest {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let brave = ClosedElsewhere.AppIdentity(bundleId: "com.brave.Browser", name: "Brave Browser", binary: "Brave Browser")
    private let mail = ClosedElsewhere.AppIdentity(bundleId: "com.apple.mail", name: "Mail", binary: "Mail")

    private func spot(_ ws: String, column: Int = 0, row: Int = 0) -> ClosedElsewhere.Spot {
        ClosedElsewhere.Spot(workspace: ws, column: column, row: row, hadColumnMates: false, cell: nil)
    }

    private let gone: (Int32) -> Bool = { _ in false }
    private let alive: (Int32) -> Bool = { _ in true }

    @Test func theSameAppAndTitleGoBackOnce() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: mail, pid: 1, title: "Inbox", spot: spot("6", column: 2, row: 1), at: t0)
        let back = closed.take(app: mail, title: "Inbox", isRunning: alive, at: t0 + 5)
        #expect(back?.workspace == "6")
        #expect(back?.column == 2)
        #expect(back?.row == 1)
        #expect(closed.take(app: mail, title: "Inbox", isRunning: alive, at: t0 + 6) == nil)
    }

    @Test func aChangedBundleIdMatchesByAppOrBinaryName() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: brave, pid: 1, title: "GitHub", spot: spot("3"), at: t0)
        let renamed = ClosedElsewhere.AppIdentity(bundleId: "com.brave.Browser.beta", name: "Brave Browser", binary: "Brave")
        #expect(closed.take(app: renamed, title: "something else", isRunning: gone, at: t0 + 1)?.workspace == "3")

        closed.noteClosed(app: brave, pid: 1, title: "GitHub", spot: spot("4"), at: t0)
        let byBinary = ClosedElsewhere.AppIdentity(bundleId: "org.other", name: "Other", binary: "Brave Browser")
        #expect(closed.take(app: byBinary, title: nil, isRunning: gone, at: t0 + 1)?.workspace == "4")
    }

    @Test func theAppAloneCountsOnlyOnceItsProcessIsGone() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: brave, pid: 7, title: "GitHub", spot: spot("3"), at: t0)
        // Brave still runs: a new window of it, titled otherwise, is the user's.
        #expect(closed.take(app: brave, title: "New Tab", isRunning: alive, at: t0 + 1) == nil)
        // Brave restarted: its window, not titled yet, goes back.
        #expect(closed.take(app: brave, title: nil, isRunning: gone, at: t0 + 1)?.workspace == "3")
    }

    @Test func theTitleAloneCountsForAnyApp() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: brave, pid: 7, title: "✳ Claude Code", spot: spot("2"), at: t0)
        #expect(closed.take(app: mail, title: "Claude Code", isRunning: alive, at: t0 + 1)?.workspace == "2")
    }

    @Test func appAndTitleBeatEitherThenTheLatestWins() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: brave, pid: 1, title: "GitHub", spot: spot("1"), at: t0)
        closed.noteClosed(app: brave, pid: 1, title: "Docs", spot: spot("2"), at: t0 + 10)
        closed.noteClosed(app: mail, pid: 2, title: "GitHub", spot: spot("3"), at: t0 + 20)
        // Brave + "GitHub" matches the first on both; the others on one.
        #expect(closed.take(app: brave, title: "GitHub", isRunning: gone, at: t0 + 30)?.workspace == "1")
        // Left: Brave "Docs" (app) and Mail "GitHub" (title): the latest.
        #expect(closed.take(app: brave, title: "GitHub", isRunning: gone, at: t0 + 31)?.workspace == "3")
        #expect(closed.take(app: brave, title: "GitHub", isRunning: gone, at: t0 + 32)?.workspace == "2")
    }

    /// filemanager, reinstalled while the screensaver ran: closed at 21:12,
    /// its window back at 21:37, a minute after the user. It opened on the
    /// focused workspace.
    @Test func timeAwayDoesNotCount() {
        let closed = ClosedElsewhere()
        var away = AwayTime()
        away.note(.screensaver, away: true, at: t0 + 30)
        away.note(.screensaver, away: false, at: t0 + 24 * 60)
        closed.away = { away }
        closed.noteClosed(app: mail, pid: 1, title: "Inbox", spot: spot("6"), at: t0)
        #expect(closed.take(app: mail, title: "Inbox", isRunning: gone, at: t0 + 25 * 60)?.workspace == "6")
    }

    @Test func nothingMatchesAfterTheSpan() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: mail, pid: 1, title: "Inbox", spot: spot("6"), at: t0)
        #expect(closed.take(app: mail, title: "Inbox", isRunning: gone, at: t0 + ClosedElsewhere.span + 1) == nil)
        #expect(closed.entries.isEmpty)
    }

    @Test func anUnrelatedWindowStaysPut() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: brave, pid: 1, title: "GitHub", spot: spot("6"), at: t0)
        #expect(closed.take(app: mail, title: "Inbox", isRunning: gone, at: t0 + 1) == nil)
        #expect(closed.take(app: mail, title: nil, isRunning: gone, at: t0 + 1) == nil)
    }

    // MARK: only a window that will tile takes a spot

    @Test func aPopupTakesNoSpotAndLeavesItForTheWindow() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: brave, pid: 7, title: "GitHub", spot: spot("3"))
        // Brave restarted; its link-hover bubble shows before its window.
        let bubble = takeClosedElsewhereSpot(windowType: .popup, app: brave, title: nil, from: closed, isRunning: gone)
        #expect(bubble == nil)
        #expect(closed.entries.count == 1)
        let window = takeClosedElsewhereSpot(windowType: .window, app: brave, title: "GitHub", from: closed, isRunning: gone)
        #expect(window?.workspace == "3")
        #expect(closed.entries.isEmpty)
    }

    @Test func aDialogTakesItsSpot() {
        let closed = ClosedElsewhere()
        closed.noteClosed(app: mail, pid: 1, title: "Inbox", spot: spot("6"))
        #expect(takeClosedElsewhereSpot(windowType: .dialog, app: mail, title: "Inbox", from: closed, isRunning: alive)?.workspace == "6")
    }

    // MARK: putting it back

    @Test func itGoesBackBesideTheWindowsAroundIt() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .single(lane: 1, slot: 0))
        layout.place(3, at: .single(lane: 1, slot: 1))
        layout.place(4, at: .soleSlot(lane: 2))
        let cell = layout.cell(of: 3)
        layout.remove(3)
        #expect(cell.map { layout.placeBeside(3, $0) } == true)
        #expect(layout.placements[3]?.lane0 == 1)
        #expect(layout.placements[3]?.slot0 == 1)
    }

    @Test func withItsNeighboursGoneItGoesBackByIndex() {
        let layout = StackingLayout(shape: .landscapeDefault)
        layout.place(1, at: .soleSlot(lane: 0))
        layout.place(2, at: .single(lane: 1, slot: 0))
        layout.place(3, at: .single(lane: 1, slot: 1))
        // A row of the second column, at row 1.
        layout.placeAt(9, column: 1, row: 1, ownColumn: false, laneWeight: 0.4)
        #expect(layout.placements[9]?.lane0 == 1)
        #expect(layout.placements[9]?.slot0 == 1)
        #expect(layout.placements[3]?.slot0 == 2)
        // A column of its own, first.
        layout.placeAt(8, column: 0, row: 0, ownColumn: true, laneWeight: 0.3)
        #expect(layout.placements[8]?.lane0 == 0)
        #expect(layout.placements[1]?.lane0 == 1)
        // Past the end: last.
        layout.placeAt(7, column: 9, row: 0, ownColumn: true, laneWeight: 0.3)
        #expect(layout.placements[7]?.lane0 == layout.usedLanes.last)
    }
}

@Suite("matchingTitle")
struct MatchingTitleTest {
    @Test func onlyLettersAndNumbersWithOneSpaceBetween() {
        #expect(matchingTitle("✳ Claude Code") == "Claude Code")
        #expect(matchingTitle("  Inbox — Mail\t(3)  ") == "Inbox Mail 3")
        #expect(matchingTitle("Grüße aus Köln") == "Gruße aus Koln")
        #expect(matchingTitle("Café – menu") == matchingTitle("Cafe - menu"))
        #expect(matchingTitle("~/src/mur") == "src mur")
        #expect(matchingTitle(" — ") == nil)
        #expect(matchingTitle("") == nil)
    }
}

@Suite("ClosedElsewhere on disk")
@MainActor
struct ClosedElsewhereOnDiskTest {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let mail = ClosedElsewhere.AppIdentity(bundleId: "com.apple.mail", name: "Mail", binary: "Mail")

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mur-closed-elsewhere-\(UUID().uuidString).json")
    }

    @Test func aRestartedMurStillKnowsTheCloses() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let before = ClosedElsewhere(url: url, at: t0)
        let cell = StackingLayout.ParkedCell(above: [4], below: [], left: [[1, 2]], right: [], laneWeight: 0.3, stripTotal: 1)
        let spot = ClosedElsewhere.Spot(workspace: "6", column: 1, row: 1, hadColumnMates: true, cell: cell)
        before.noteClosed(app: mail, pid: 9, title: "Inbox — Mail", spot: spot, at: t0)
        before.flush()

        let after = ClosedElsewhere(url: url, at: t0 + 5)
        let back = after.take(app: mail, title: "Inbox Mail", isRunning: { _ in false }, at: t0 + 5)
        #expect(back?.workspace == "6")
        #expect(back?.column == 1)
        #expect(back?.row == 1)
        #expect(back?.cell?.above == [4])
        #expect(back?.cell?.left == [[1, 2]])
        after.flush()
        // Taken, and the file says so.
        #expect(ClosedElsewhere(url: url, at: t0 + 6).entries.isEmpty)
    }

    @Test func oldClosesAreDroppedOnLoad() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let before = ClosedElsewhere(url: url, at: t0)
        let spot = ClosedElsewhere.Spot(workspace: "2", column: 0, row: 0, hadColumnMates: false, cell: nil)
        before.noteClosed(app: mail, pid: 9, title: "Inbox", spot: spot, at: t0)
        before.flush()
        #expect(ClosedElsewhere(url: url, at: t0 + ClosedElsewhere.span + 1).entries.isEmpty)
    }

    /// An app quitting with many windows on other workspaces: one write for
    /// all of them, a moment later, not one per close on the main thread.
    @Test func manyClosesAreWrittenOnceAMomentLater() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ClosedElsewhere(url: url, at: t0, saveDelay: .milliseconds(50))
        for i in 0 ..< 10 {
            let spot = ClosedElsewhere.Spot(workspace: "2", column: i, row: 0, hadColumnMates: false, cell: nil)
            store.noteClosed(app: mail, pid: 9, title: "Window \(i)", spot: spot, at: t0)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        for _ in 0 ..< 100 where !FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ClosedElsewhere(url: url, at: t0 + 1).entries.count == 10)
    }

    /// mur quitting: the pending write happens now, and it is private.
    @Test func flushWritesThePendingSavePrivately() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ClosedElsewhere(url: url, at: t0, saveDelay: .seconds(3600))
        let spot = ClosedElsewhere.Spot(workspace: "2", column: 0, row: 0, hadColumnMates: false, cell: nil)
        store.noteClosed(app: mail, pid: 9, title: "Inbox", spot: spot, at: t0)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        store.flush()
        #expect(ClosedElsewhere(url: url, at: t0 + 1).entries.count == 1)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aMissingOrBrokenFileIsNoRecords() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(ClosedElsewhere(url: url, at: t0).entries.isEmpty)
        try Data("not json".utf8).write(to: url)
        #expect(ClosedElsewhere(url: url, at: t0).entries.isEmpty)
    }
}
