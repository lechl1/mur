@testable import AppBundle
import Foundation
import Testing

@MainActor @Suite struct AwayTimeTest {
    let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func onlyTimeAtTheMacCounts() {
        var away = AwayTime()
        #expect(away.presentTime(from: t0, to: t0 + 100) == 100)
        away.note(.screensaver, away: true, at: t0 + 10)
        // The lock screen comes up under the screensaver, and outlasts it.
        away.note(.screenLocked, away: true, at: t0 + 20)
        away.note(.screensaver, away: false, at: t0 + 30)
        #expect(away.isAway)
        #expect(away.presentTime(from: t0, to: t0 + 50) == 10) // away since 10
        away.note(.screenLocked, away: false, at: t0 + 60)
        #expect(!away.isAway)
        #expect(away.presentTime(from: t0, to: t0 + 100) == 50)
        // A span starting while away counts from the return.
        #expect(away.presentTime(from: t0 + 40, to: t0 + 100) == 40)
        #expect(away.presentTime(from: t0 + 70, to: t0 + 100) == 30)
    }

    @Test func aSpanPastWhileAwayStillHolds() {
        var away = AwayTime()
        let launch = t0
        away.note(.displaysAsleep, away: true, at: launch - 5)
        away.note(.displaysAsleep, away: false, at: launch + 24 * 60)
        // filemanager's process started at 21:13 under the screensaver, its
        // window came 24 minutes later, seconds after the user.
        #expect(RelaunchedApps.isFreshLaunch(launch, at: launch + 24 * 60 + 10, away: away))
        #expect(!RelaunchedApps.isFreshLaunch(launch, at: launch + 24 * 60 + 10))

        var apps = RelaunchedApps()
        apps.noteTerminated("filemanager", at: launch)
        #expect(apps.isRelaunch("filemanager", at: launch + 30 * 60, away: away))
        #expect(!apps.isRelaunch("filemanager", at: launch + 30 * 60, away: AwayTime()))
    }

    @Test func oldSpellsAreForgotten() {
        var away = AwayTime()
        away.note(.screenLocked, away: true, at: t0)
        away.note(.screenLocked, away: false, at: t0 + 100)
        let later = t0 + AwayTime.memory + 200
        away.note(.screensaver, away: true, at: later)
        away.note(.screensaver, away: false, at: later + 1)
        #expect(away.presentTime(from: t0, to: t0 + 200) == 200)
    }
}

@MainActor @Suite struct BackgroundLaunchWindowsTest {
    /// depot reopens filemanager, which had one window: that one goes back
    /// whenever it comes; a ⌘N after it is the user's.
    @Test func asManyAsTheAppHadGhosts() {
        var windows = BackgroundLaunchWindows()
        let first = windows.take(pid: 50, ghosts: { 1 })
        // Fixed at its first window: more ghosts later change nothing.
        let second = windows.take(pid: 50, ghosts: { 5 })
        #expect(first)
        #expect(!second)
        // Another process of it starts over.
        let taken = (0 ..< 3).map { _ in windows.take(pid: 51, ghosts: { 2 }) }
        #expect(taken == [true, true, false])
    }

    @Test func noGhostsNothingGoesBack() {
        var windows = BackgroundLaunchWindows()
        let none = windows.take(pid: 50, ghosts: { 0 })
        windows.forget(pid: 50) // it quit; the pid can come back as another
        let again = windows.take(pid: 50, ghosts: { 1 })
        #expect(!none)
        #expect(again)
    }
}
