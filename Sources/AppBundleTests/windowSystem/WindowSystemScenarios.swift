@testable import AppBundle
import AppKit
import os
import Testing

/// mur — where a scenario's windows come from, and how it waits. The fake
/// suite runs the scenarios on `FakeWindowSystem` (`FakeScenarioHost`), the
/// real suite on macOS (`RealScenarioHost`, windows of a throwaway
/// process). Same steps, same expectations: a fake that no longer behaves
/// like macOS fails the real suite.
protocol ScenarioHost {
    var system: any WindowSystem { get }
    /// Opens one app with these windows, every window snapping its size to
    /// `sizeStep` if given. The window ids come back in the order given.
    func open(_ windows: [ScenarioWindow], sizeStep: CGSize?) async throws -> (pid: pid_t, windowIds: [UInt32])
    /// Waits for what the system does a moment later (echoes, the window
    /// server catching up).
    func settle() async
    /// The app closes the window.
    func close(pid: pid_t, windowId: UInt32) async
    /// The app stops answering (hangs) or answers again.
    func setResponsive(pid: pid_t, _ value: Bool) async
    /// The app quits.
    func quit(pid: pid_t) async
    /// Whether this process is sent NSWorkspace's app notifications.
    var deliversWorkspaceEvents: Bool { get }
}

/// The bundle id of the scenarios' app (`MurTestWindows`'s Info.plist).
let scenarioAppBundleId = "com.mur.test-windows"


struct ScenarioWindow {
    /// No `:` (`MurTestWindows` splits its arguments on it).
    let title: String
    /// In Accessibility's coordinates: from the main screen's top-left.
    let frame: CGRect
    var minSize: CGSize? = nil
    var maxSize: CGSize? = nil
}

/// Collects the notifications an observation delivers, from any thread.
final class AxEventLog: Sendable {
    private let events = OSAllocatedUnfairLock<[AxEvent]>(initialState: [])
    func append(_ event: AxEvent) { events.withLock { $0.append(event) } }
    func take() -> [AxEvent] { events.withLock { state in defer { state = [] }; return state } }
}

/// Collects what `observeWorkspace` delivers, from any thread.
final class WorkspaceEventLog: Sendable {
    private let events = OSAllocatedUnfairLock<[WorkspaceEvent]>(initialState: [])
    func append(_ event: WorkspaceEvent) { events.withLock { $0.append(event) } }
    func take() -> [WorkspaceEvent] { events.withLock { state in defer { state = [] }; return state } }
}

/// The scenarios, each checking one behaviour of the window system that mur
/// depends on, or a quirk the fake models.
enum WindowSystemScenarios {
    static let frame = CGRect(x: 80, y: 120, width: 420, height: 320)

    /// What Accessibility and the window server say about a plain window.
    static func aWindowIsDescribedAlike(_ host: some ScenarioHost) async throws {
        let (pid, ids) = try await host.open([ScenarioWindow(title: "mur test - described", frame: frame)], sizeStep: nil)
        await host.settle()
        let id = try #require(ids.first)
        #expect(try host.system.axWindowIds(pid: pid).contains(id))
        let info = try #require(try host.system.axWindow(pid: pid, windowId: id))
        #expect(info.role == kAXWindowRole)
        #expect(info.subrole == kAXStandardWindowSubrole)
        #expect(info.title == "mur test - described")
        #expect(info.frame == frame)
        #expect(!info.isMinimized && !info.isFullscreen)
        let listed = try #require(host.system.windowServerWindows(.window(id))?.first)
        #expect(listed.ownerPid == pid)
        #expect(listed.bounds == frame)
        #expect(listed.layer == 0)
        #expect(listed.alpha == 1)
        #expect(listed.isOnScreen)
        #expect(host.system.windowServerWindows(.onScreen)?.contains { $0.windowId == id } == true)
    }

    /// A write is applied before the call returns, and echoed later, once
    /// per change: a size write that keeps the top-left posts no AXMoved,
    /// writing the position the window already has posts nothing.
    static func aWriteIsEchoedOncePerChange(_ host: some ScenarioHost) async throws {
        let (pid, ids) = try await host.open([ScenarioWindow(title: "mur test - echo", frame: frame)], sizeStep: nil)
        await host.settle()
        let id = try #require(ids.first)
        let log = AxEventLog()
        let observation = try #require(host.system.observeAx(pid: pid, on: [.windows]) { log.append($0) })
        defer { observation.stop() }

        try host.system.setAxFrame(pid: pid, windowId: id, topLeft: nil, size: CGSize(width: 380, height: 300))
        #expect(try host.system.axWindow(pid: pid, windowId: id)?.frame == CGRect(x: 80, y: 120, width: 380, height: 300))
        await host.settle()
        #expect(log.take() == [AxEvent(notification: .resized, windowId: id)])

        try host.system.setAxFrame(pid: pid, windowId: id, topLeft: CGPoint(x: 100, y: 150), size: nil)
        await host.settle()
        #expect(log.take() == [AxEvent(notification: .moved, windowId: id)])

        try host.system.setAxFrame(pid: pid, windowId: id, topLeft: CGPoint(x: 100, y: 150), size: nil)
        await host.settle()
        #expect(log.take() == [])
    }

    /// An app keeps its window at least its minimum size: the write
    /// succeeds, the window stays at the minimum, and the change is echoed.
    static func aMinimumSizeWins(_ host: some ScenarioHost) async throws {
        let window = ScenarioWindow(title: "mur test - minimum", frame: frame, minSize: CGSize(width: 400, height: 300))
        let (pid, ids) = try await host.open([window], sizeStep: nil)
        await host.settle()
        let id = try #require(ids.first)
        let log = AxEventLog()
        let observation = try #require(host.system.observeAx(pid: pid, on: [.windows]) { log.append($0) })
        defer { observation.stop() }

        try host.system.setAxFrame(pid: pid, windowId: id, topLeft: frame.origin, size: CGSize(width: 200, height: 100))
        #expect(try host.system.axWindow(pid: pid, windowId: id)?.frame?.size == CGSize(width: 400, height: 300))
        await host.settle()
        #expect(log.take() == [AxEvent(notification: .resized, windowId: id)])
        #expect(host.system.windowServerWindows(.window(id))?.first?.bounds?.size == CGSize(width: 400, height: 300))
    }

    /// TailRemote: one width, heights in a narrow range. The probe finds
    /// the fixed axis, a window of one size, and a window at its minimum
    /// that still grows; each is left at its size.
    static func aWindowOfOneWidthIsFoundByTheProbe(_ host: some ScenarioHost) async throws {
        let size = CGSize(width: 500, height: 615)
        let rect = CGRect(origin: frame.origin, size: size)
        let windows = [
            ScenarioWindow(title: "mur test - one width", frame: rect, minSize: CGSize(width: 500, height: 565), maxSize: CGSize(width: 500, height: 665)),
            ScenarioWindow(title: "mur test - one size", frame: rect, minSize: size, maxSize: size),
            ScenarioWindow(title: "mur test - at minimum", frame: rect, minSize: size),
        ]
        let (pid, ids) = try await host.open(windows, sizeStep: nil)
        await host.settle()
        let fixed = ids.map { SizeProbe.isFixedOnAnAxis(host.system, pid: pid, windowId: $0) }
        #expect(fixed == [true, true, false])
        for id in ids {
            #expect(try host.system.axWindow(pid: pid, windowId: id)?.frame?.size == size)
        }
    }

    /// An app that snaps its size to steps (a terminal's rows and columns)
    /// takes the size it was given, then its own: two echoes, and the read
    /// right after the write already gives the snapped size.
    static func anAppSnapsToItsSteps(_ host: some ScenarioHost) async throws {
        let (pid, ids) = try await host.open([ScenarioWindow(title: "mur test - steps", frame: frame)], sizeStep: CGSize(width: 10, height: 20))
        await host.settle()
        let id = try #require(ids.first)
        let log = AxEventLog()
        let observation = try #require(host.system.observeAx(pid: pid, on: [.windows]) { log.append($0) })
        defer { observation.stop() }

        try host.system.setAxFrame(pid: pid, windowId: id, topLeft: nil, size: CGSize(width: 455, height: 333))
        #expect(try host.system.axWindow(pid: pid, windowId: id)?.frame?.size == CGSize(width: 450, height: 320))
        await host.settle()
        #expect(log.take() == Array(repeating: AxEvent(notification: .resized, windowId: id), count: 2))
    }

    /// An animation's in-between frame is one size and one position write,
    /// in the order asked for: each answered at once, each echoed once. The
    /// app's minimum holds here too.
    static func anAnimationFrameIsOneWriteOfEach(_ host: some ScenarioHost) async throws {
        let window = ScenarioWindow(title: "mur test - animated", frame: frame, minSize: CGSize(width: 300, height: 200))
        let (pid, ids) = try await host.open([window], sizeStep: nil)
        await host.settle()
        let id = try #require(ids.first)
        let log = AxEventLog()
        let observation = try #require(host.system.observeAx(pid: pid, on: [.windows]) { log.append($0) })
        defer { observation.stop() }

        try host.system.setAxFrameForAnimation(pid: pid, windowId: id, frame: CGRect(x: 100, y: 130, width: 380, height: 300), sizeFirst: true)
        #expect(try host.system.axWindow(pid: pid, windowId: id)?.frame == CGRect(x: 100, y: 130, width: 380, height: 300))
        await host.settle()
        #expect(Set(log.take().map(\.notification)) == [.resized, .moved])

        try host.system.setAxFrameForAnimation(pid: pid, windowId: id, frame: CGRect(x: 90, y: 130, width: 250, height: 300), sizeFirst: false)
        #expect(try host.system.axWindow(pid: pid, windowId: id)?.frame == CGRect(x: 90, y: 130, width: 300, height: 300))
        await host.settle()
        #expect(Set(log.take().map(\.notification)) == [.resized, .moved])
    }

    /// Subscribed on the app element, a window's close is seen; the
    /// destroyed element can't say which window it was.
    static func aCloseIsSeenOnTheAppElement(_ host: some ScenarioHost) async throws {
        let windows = [ScenarioWindow(title: "mur test - closes", frame: frame), ScenarioWindow(title: "mur test - stays", frame: frame.offsetBy(dx: 40, dy: 40))]
        let (pid, ids) = try await host.open(windows, sizeStep: nil)
        await host.settle()
        try #require(ids.count == 2)
        let (closing, staying) = (ids[0], ids[1])
        let log = AxEventLog()
        let observation = try #require(host.system.observeAx(pid: pid, on: [.app]) { log.append($0) })
        defer { observation.stop() }

        await host.close(pid: pid, windowId: closing)
        await host.settle()
        #expect(log.take().contains { $0.notification == .destroyed && $0.windowId == nil })
        #expect(try host.system.axWindowIds(pid: pid) == [staying])
        #expect(try host.system.axWindow(pid: pid, windowId: closing) == nil)
        #expect(host.system.windowServerWindows(.onScreen)?.contains { $0.windowId == closing } == false)
    }

    /// A hung app is still running and its windows still drawn, but every
    /// Accessibility call fails with `cannotComplete` until it answers again.
    static func aHungAppKeepsItsWindowsButDoesNotAnswer(_ host: some ScenarioHost) async throws {
        let (pid, ids) = try await host.open([ScenarioWindow(title: "mur test - hangs", frame: frame)], sizeStep: nil)
        await host.settle()
        let id = try #require(ids.first)

        await host.setResponsive(pid: pid, false)
        #expect(throws: AxError.cannotComplete) { try host.system.axWindowIds(pid: pid) }
        #expect(host.system.isProcessRunning(pid))
        #expect(host.system.windowServerWindows(.window(id))?.first?.isOnScreen == true)

        await host.setResponsive(pid: pid, true)
        #expect(try host.system.axWindowIds(pid: pid) == [id])
    }

    /// A running app as NSRunningApplication describes it, and its quit as
    /// NSWorkspace reports it: gone from the running apps and the process
    /// table, its windows with it, `terminated` delivered a moment later.
    static func anAppIsDescribedAndItsQuitIsSeen(_ host: some ScenarioHost) async throws {
        let (pid, ids) = try await host.open([ScenarioWindow(title: "mur test - quits", frame: frame)], sizeStep: nil)
        await host.settle()
        let app = try #require(host.system.runningApp(pid: pid))
        #expect(app.pid == pid)
        #expect(app.bundleId == scenarioAppBundleId)
        #expect(app.activationPolicy == .prohibited) // LSBackgroundOnly
        #expect(!app.isTerminated)
        #expect(!app.isHidden)
        // Started as a plain process, not through LaunchServices: no date.
        #expect(app.launchDate == nil)
        #expect(host.system.runningApps.contains { $0.pid == pid })
        #expect(host.system.isProcessRunning(pid))

        let log = WorkspaceEventLog()
        let observation = host.system.observeWorkspace { log.append($0) }
        defer { observation.stop() }
        await host.quit(pid: pid)
        await host.settle()
        // macOS drops it from the running apps a moment after the process
        // exits, sometimes after the settle (once in five runs).
        for _ in 0 ..< 10 where host.system.runningApps.contains(where: { $0.pid == pid }) {
            await host.settle()
        }
        if host.deliversWorkspaceEvents {
            #expect(log.take().contains(.terminated(pid: pid, bundleId: scenarioAppBundleId)))
        }
        #expect(!host.system.isProcessRunning(pid))
        #expect(!host.system.runningApps.contains { $0.pid == pid })
        #expect(host.system.runningApp(pid: pid)?.isTerminated != false)
        #expect(host.system.windowServerWindows(.onScreen)?.contains { ids.contains($0.windowId) } == false)
    }
}

/// The fake suite's host: a private `FakeWindowSystem`, so a scenario never
/// shares one with a test that installed the global fake.
final class FakeScenarioHost: ScenarioHost {
    let fake = FakeWindowSystem()
    var system: any WindowSystem { fake }
    private var nextPid: pid_t = 1000
    private var nextWindowId: UInt32 = 1

    func open(_ windows: [ScenarioWindow], sizeStep: CGSize?) async throws -> (pid: pid_t, windowIds: [UInt32]) {
        let pid = nextPid
        nextPid += 1
        fake.launchApp(pid: pid, bundleId: scenarioAppBundleId, activationPolicy: .prohibited, launchDate: nil)
        fake.updateApp(pid) { $0.sizeStep = sizeStep }
        var ids: [UInt32] = []
        for window in windows {
            let id = nextWindowId
            nextWindowId += 1
            fake.openWindow(FakeWindowSystem.FakeWindow(windowId: id, pid: pid, title: window.title, frame: window.frame, minSize: window.minSize ?? .zero))
            if let maxSize = window.maxSize { fake.updateWindow(id) { $0.maxSize = maxSize } }
            ids.append(id)
        }
        return (pid, ids)
    }

    func settle() async { fake.settle() }
    func close(pid _: pid_t, windowId: UInt32) async { fake.closeWindow(windowId) }
    func setResponsive(pid: pid_t, _ value: Bool) async { fake.setResponsive(pid, value) }
    func quit(pid: pid_t) async { fake.quitApp(pid) }
    let deliversWorkspaceEvents = true
}
