@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("AppInstanceCounts")
struct AppInstanceCountsTest {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func countsOpensAndCloses() {
        var counts = AppInstanceCounts()
        counts.opened("ghostty", at: t0)
        counts.opened("ghostty", at: t0)
        counts.opened("mail", at: t0)
        counts.closed("ghostty", at: t0)
        #expect(counts.count("ghostty") == 1)
        #expect(counts.count("mail") == 1)
        counts.closed("mail", at: t0)
        counts.closed("mail", at: t0)
        #expect(counts.count("mail") == 0)
    }

    /// The reported bug: a ⌘N terminal raises the count above the windows
    /// mur waits for, so it is new and stays where it opened.
    @Test func aWindowAboveTheExpectedCountIsNew() {
        #expect(AppInstanceCounts.isNewInstance(count: 6, expected: 5))
        #expect(!AppInstanceCounts.isNewInstance(count: 5, expected: 5))
        #expect(!AppInstanceCounts.isNewInstance(count: 2, expected: 5))
        #expect(AppInstanceCounts.isNewInstance(count: 1, expected: 0))
        #expect(!AppInstanceCounts.isNewInstance(count: 9, expected: nil))
    }

    /// A quitting app closes its windows before it terminates: the count it
    /// had is the one just before, not the 0 at termination.
    @Test func countAtQuitIsThePeakJustBefore() {
        var counts = AppInstanceCounts()
        for _ in 0 ..< 3 { counts.opened("ghostty", at: t0) }
        let quitting = t0.addingTimeInterval(3600)
        for i in 0 ..< 3 { counts.closed("ghostty", at: quitting.addingTimeInterval(Double(i) * 0.1)) }
        counts.noteTerminated("ghostty", at: quitting.addingTimeInterval(1))
        #expect(counts.countAtQuit("ghostty") == 3)
        #expect(counts.countAtQuit("mail") == nil)
    }

    /// Windows the user closed long before the quit don't count.
    @Test func windowsClosedLongBeforeTheQuitDontCount() {
        var counts = AppInstanceCounts()
        for _ in 0 ..< 4 { counts.opened("ghostty", at: t0) }
        for _ in 0 ..< 3 { counts.closed("ghostty", at: t0.addingTimeInterval(60)) }
        let quit = t0.addingTimeInterval(600)
        counts.closed("ghostty", at: quit)
        counts.noteTerminated("ghostty", at: quit)
        #expect(counts.countAtQuit("ghostty") == 1)
    }
}
