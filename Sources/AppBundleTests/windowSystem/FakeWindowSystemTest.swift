@testable import AppBundle
import AppKit
import Testing

/// mur — the scenarios `RealWindowSystemTest` runs against macOS, here
/// against the fake: the fast, deterministic half.
@Suite("window system: fake")
struct FakeWindowSystemTest {
    @Test func aWindowIsDescribedAlike() async throws {
        try await WindowSystemScenarios.aWindowIsDescribedAlike(FakeScenarioHost())
    }

    @Test func aWriteIsEchoedOncePerChange() async throws {
        try await WindowSystemScenarios.aWriteIsEchoedOncePerChange(FakeScenarioHost())
    }

    @Test func aMinimumSizeWins() async throws {
        try await WindowSystemScenarios.aMinimumSizeWins(FakeScenarioHost())
    }

    @Test func anAppSnapsToItsSteps() async throws {
        try await WindowSystemScenarios.anAppSnapsToItsSteps(FakeScenarioHost())
    }

    @Test func anAnimationFrameIsOneWriteOfEach() async throws {
        try await WindowSystemScenarios.anAnimationFrameIsOneWriteOfEach(FakeScenarioHost())
    }

    @Test func aCloseIsSeenOnTheAppElement() async throws {
        try await WindowSystemScenarios.aCloseIsSeenOnTheAppElement(FakeScenarioHost())
    }

    @Test func aHungAppKeepsItsWindowsButDoesNotAnswer() async throws {
        try await WindowSystemScenarios.aHungAppKeepsItsWindowsButDoesNotAnswer(FakeScenarioHost())
    }

    @Test func aWindowOfOneWidthIsFoundByTheProbe() async throws {
        try await WindowSystemScenarios.aWindowOfOneWidthIsFoundByTheProbe(FakeScenarioHost())
    }

    @Test func anAppIsDescribedAndItsQuitIsSeen() async throws {
        try await WindowSystemScenarios.anAppIsDescribedAndItsQuitIsSeen(FakeScenarioHost())
    }
}

/// The quirks only the fake can stage (no throwaway window of ours behaves
/// like Brave's bubble or Dimify's ghost), and mur's logic meeting them.
@Suite("window system: fake quirks")
struct FakeWindowSystemQuirkTest {
    let fake = FakeWindowSystem()
    let pid: pid_t = 42

    init() { fake.addApp(pid: pid) }

    func open(_ id: UInt32, _ frame: CGRect, role: String = kAXWindowRole) {
        var window = FakeWindowSystem.FakeWindow(windowId: id, pid: pid, title: "w\(id)", frame: frame)
        window.role = role
        fake.openWindow(window)
    }

    /// Brave's link-hover bubble: an AXHelpTag, its element destroyed on
    /// every hide and made again on the next show, under the same id.
    @Test func aHoverBubbleElementComesAndGoesUnderOneId() throws {
        open(7, CGRect(x: 0, y: 900, width: 420, height: 26), role: "AXHelpTag")
        #expect(try fake.axWindow(pid: pid, windowId: 7)?.role == "AXHelpTag")
        fake.destroyAxElement(7)
        #expect(try fake.axWindow(pid: pid, windowId: 7) == nil)
        #expect(try fake.axWindowIds(pid: pid) == [])
        fake.recreateAxElement(7)
        #expect(try fake.axWindowIds(pid: pid) == [7])
    }

    /// The window server lists a new window a moment after Accessibility:
    /// asked at once, its size is unknown (and an unknown size never counts
    /// as too small to tile).
    @Test func theWindowServerLagsANewWindow() {
        open(7, CGRect(x: 0, y: 900, width: 420, height: 26))
        #expect(fake.windowServerWindows(.window(7)) == [])
        fake.settle()
        #expect(fake.windowServerWindows(.window(7))?.first?.bounds?.size == CGSize(width: 420, height: 26))
    }

    /// Subscribed only on the window, a close from an unreliable app is
    /// never heard; on the app element it always is.
    @Test func aWindowsOwnDestroyedNotificationIsUnreliable() {
        fake.updateApp(pid) { $0.deliversWindowDestroyed = false }
        open(1, CGRect(x: 0, y: 0, width: 500, height: 400))
        let onWindows = AxEventLog()
        let onApp = AxEventLog()
        let observations = [
            fake.observeAx(pid: pid, on: [.windows]) { onWindows.append($0) },
            fake.observeAx(pid: pid, on: [.app]) { onApp.append($0) },
        ]
        defer { observations.forEach { $0?.stop() } }
        fake.closeWindow(1)
        fake.settle()
        #expect(onWindows.take() == [])
        #expect(onApp.take() == [AxEvent(notification: .destroyed, windowId: nil)])
    }

    /// NSWorkspace's notifications come a moment after the fact, each once;
    /// an app that was running before mur posts none.
    @Test func appsComeAndGoAsNSWorkspaceSays() {
        let log = WorkspaceEventLog()
        let observation = fake.observeWorkspace { log.append($0) }
        defer { observation.stop() }
        fake.launchApp(pid: 50, bundleId: "lab.home.filemanager")
        #expect(fake.runningApps.map(\.pid) == [pid, 50])
        #expect(log.take() == [])
        fake.settle()
        #expect(log.take() == [.launched(pid: 50, bundleId: "lab.home.filemanager")])

        fake.activateApp(50)
        fake.activateApp(50)
        #expect(fake.frontmostApp?.pid == 50)
        fake.hideApp(50)
        fake.hideApp(50, false)
        fake.settle()
        #expect(log.take() == [
            .activated(pid: 50, bundleId: "lab.home.filemanager"),
            .hidden(pid: 50, bundleId: "lab.home.filemanager"),
            .unhidden(pid: 50, bundleId: "lab.home.filemanager"),
        ])
    }

    /// The lock screen, the screensaver, the displays sleeping: a moment
    /// later, like the app events; locking shows at once.
    @Test func goingAwayIsSeen() {
        let log = WorkspaceEventLog()
        let observation = fake.observeWorkspace { log.append($0) }
        defer { observation.stop() }
        fake.setAway(.screensaver)
        fake.setAway(.screenLocked)
        #expect(fake.isScreenLocked)
        fake.setAway(.screensaver, false)
        fake.settle()
        #expect(log.take() == [.away(.screensaver), .away(.screenLocked), .back(.screensaver)])
        fake.setAway(.screenLocked, false)
        #expect(!fake.isScreenLocked)
    }

    /// Quitting (`terminate`, as ⌘Q): its windows close with it and their
    /// elements are destroyed, its process is gone, it is no longer
    /// frontmost; `NSRunningApplication` still answers, terminated.
    @Test func aQuittingAppTakesItsWindows() throws {
        fake.launchApp(pid: 50, bundleId: "lab.home.filemanager")
        fake.openWindow(FakeWindowSystem.FakeWindow(windowId: 3, pid: 50, title: "filemanager", frame: CGRect(x: 0, y: 0, width: 500, height: 400)))
        open(4, CGRect(x: 500, y: 0, width: 500, height: 400))
        fake.activateApp(50)
        fake.settle()
        let onApp = AxEventLog()
        let observation = fake.observeAx(pid: 50, on: [.app]) { onApp.append($0) }
        defer { observation?.stop() }

        #expect(try #require(fake.runningApp(pid: 50)).terminate())
        fake.settle()
        #expect(onApp.take() == [AxEvent(notification: .destroyed, windowId: nil)])
        #expect(fake.runningApp(pid: 50)?.isTerminated == true)
        #expect(fake.runningApps.map(\.pid) == [pid])
        #expect(!fake.isProcessRunning(50))
        #expect(fake.frontmostApp == nil)
        #expect(fake.windowServerWindows(.all)?.map(\.windowId) == [4])
        #expect(throws: AxError.self) { try fake.axWindowIds(pid: 50) }
    }

    /// Minimized, or its app hidden: still in Accessibility's list, off screen.
    @Test func minimizedAndHiddenWindowsLeaveTheScreen() throws {
        open(1, CGRect(x: 0, y: 0, width: 500, height: 400))
        open(2, CGRect(x: 500, y: 0, width: 500, height: 400))
        fake.settle()
        fake.minimize(1)
        #expect(try fake.axWindow(pid: pid, windowId: 1)?.isMinimized == true)
        #expect(fake.windowServerWindows(.onScreen)?.map(\.windowId) == [2])
        fake.hideApp(pid)
        #expect(try fake.axWindowIds(pid: pid) == [1, 2])
        #expect(fake.windowServerWindows(.onScreen) == [])
        #expect(fake.windowServerWindows(.all)?.count == 2)
    }
}

/// mur's own logic on the installed fake (`installFakeWindowSystem`).
@Suite("window system: mur on the fake", .serialized)
@MainActor
struct MurOnFakeWindowSystemTest {
    let fake = FakeWindowSystem.shared
    let pid: pid_t = 77

    init() {
        setUpWorkspacesForTests()
        fake.addApp(pid: pid)
    }

    /// Dimify's closed settings window is drawn transparent and 0×0; a
    /// window AX still lists after it closed has no window-server entry.
    /// Both are ghosts; a drawn window isn't.
    @Test func ghostsAreTheWindowsTheWindowServerDoesNotDraw() {
        for (id, drawing) in [(1, FakeWindowSystem.Drawing.normal), (2, .transparentZeroSize), (3, .unlisted)] {
            var window = FakeWindowSystem.FakeWindow(windowId: UInt32(id), pid: pid, frame: CGRect(x: 0, y: 0, width: 600, height: 500))
            window.drawing = drawing
            fake.openWindow(window)
        }
        fake.settle()
        let start = Date.now
        #expect(windowServerGhostIds(among: [1, 2, 3], now: start) == [2])
        #expect(windowServerGhostIds(among: [1, 2, 3], now: start + unlistedGhostGrace) == [2, 3])
    }

    /// The window server lists a new window after Accessibility does: a
    /// refresh in between must not take it out of its tile.
    @Test func aWindowNotListedYetIsNoGhost() {
        fake.openWindow(FakeWindowSystem.FakeWindow(windowId: 1, pid: pid, frame: CGRect(x: 600, y: 0, width: 600, height: 500)))
        fake.settle()
        fake.openWindow(FakeWindowSystem.FakeWindow(windowId: 5, pid: pid, frame: CGRect(x: 0, y: 500, width: 600, height: 500)))
        let start = Date.now
        #expect(windowServerGhostIds(among: [1, 5], now: start).isEmpty)
        fake.settle()
        #expect(windowServerGhostIds(among: [1, 5], now: start + unlistedGhostGrace).isEmpty)
    }

    /// A link-hover bubble is too small to tile once the window server
    /// lists it; before, its size is unknown.
    @Test func aBubbleIsMeasuredByTheWindowServer() {
        fake.openWindow(FakeWindowSystem.FakeWindow(windowId: 9, pid: pid, frame: CGRect(x: 0, y: 900, width: 420, height: 26)))
        #expect(windowServerSize(9) == nil)
        fake.settle()
        #expect(windowServerSize(9).map(isTooSmallToTile) == true)
    }

    /// depot's `open <bundle>`: no app asked for the launch, launchd is the
    /// parent. A terminal's `just dev` has a shell parent; the Dock is an
    /// app that asked.
    @Test func aLaunchNoAppAskedForStartsInTheBackground() {
        fake.addApp(pid: 100, parentPid: 1, hasParentApp: false)
        fake.addApp(pid: 101, parentPid: 555, hasParentApp: false)
        fake.addApp(pid: 102, parentPid: 1, hasParentApp: true)
        fake.addApp(pid: 103, parentPid: 1, hasParentApp: nil)
        #expect(startedInBackground(pid: 100, fake) == true)
        #expect(startedInBackground(pid: 101, fake) == false)
        #expect(startedInBackground(pid: 102, fake) == false)
        #expect(startedInBackground(pid: 103, fake) == nil)
    }

    /// The layout writes through the fake, and the app answers: below its
    /// minimum, the window stays at the minimum (Spotify).
    @Test func aTestWindowAnswersAWriteLikeItsApp() async throws {
        let window = TestWindow.new(id: 5, parent: Workspace.get(byName: "a").rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800))
        fake.updateWindow(5) { $0.minSize = CGSize(width: 800, height: 0) }
        window.setAxFrame(CGPoint(x: 10, y: 20), CGSize(width: 400, height: 600))
        let rect = try #require(try await window.getAxRect())
        #expect(rect.topLeftCorner == CGPoint(x: 10, y: 20))
        #expect(rect.size == CGSize(width: 800, height: 600))
    }

    @Test func aClosedProcessIsNotRunning() {
        #expect(isProcessRunning(pid))
        fake.updateApp(pid) { $0.isRunning = false }
        #expect(!isProcessRunning(pid))
    }
}
