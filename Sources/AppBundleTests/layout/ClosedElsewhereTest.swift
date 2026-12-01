@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("ClosedElsewhere")
@MainActor
struct ClosedElsewhereTest {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func aWindowWithTheSameTitleGoesBackOnce() {
        var closed = ClosedElsewhere()
        closed.noteClosed(title: "Inbox — Mail", workspace: "6", at: t0)
        #expect(closed.take(title: "Inbox — Mail", at: t0 + 5) == "6")
        // Taken: a second window with that title stays where it opens.
        #expect(closed.take(title: "Inbox — Mail", at: t0 + 6) == nil)
    }

    @Test func theTitleIsNormalised() {
        var closed = ClosedElsewhere()
        closed.noteClosed(title: "✳ Claude Code", workspace: "2", at: t0)
        #expect(closed.take(title: "Claude Code", at: t0 + 1) == "2")
    }

    @Test func anotherTitleOrAnOldCloseNamesNothing() {
        var closed = ClosedElsewhere()
        closed.noteClosed(title: "Spotify", workspace: "9", at: t0)
        #expect(closed.take(title: "Music", at: t0 + 1) == nil)
        #expect(closed.take(title: "Spotify", at: t0 + ClosedElsewhere.span + 1) == nil)
    }

    @Test func theLatestCloseWins() {
        var closed = ClosedElsewhere()
        closed.noteClosed(title: "notes", workspace: "3", at: t0)
        closed.noteClosed(title: "notes", workspace: "5", at: t0 + 10)
        #expect(closed.take(title: "notes", at: t0 + 11) == "5")
        #expect(closed.take(title: "notes", at: t0 + 12) == "3")
    }

    @Test func anEmptyTitleIsNeverRemembered() {
        var closed = ClosedElsewhere()
        closed.noteClosed(title: "", workspace: "4", at: t0)
        #expect(closed.entries.isEmpty)
        #expect(closed.take(title: "", at: t0) == nil)
    }
}
