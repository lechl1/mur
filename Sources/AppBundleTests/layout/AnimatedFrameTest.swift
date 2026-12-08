@testable import AppBundle
import Common
import Foundation
import Testing

/// mur — animations played out on the fake, frame by frame, the way the
/// screen shows them: the real `WindowAnimator` springs, the fake's clock
/// and display frames, and each frame answered by the app.
@Suite("animated frames", .serialized)
@MainActor
struct AnimatedFrameTest {
    init() { setUpWorkspacesForTests() }

    private var fake: FakeWindowSystem { FakeWindowSystem.shared }
    private let start = Rect(topLeftX: 0, topLeftY: 0, width: 500, height: 600)
    private let end = Rect(topLeftX: 300, topLeftY: 0, width: 700, height: 600)

    private func frame(_ window: Window) -> CGRect? {
        try? fake.axWindow(pid: TestApp.shared.pid, windowId: window.windowId)?.frame
    }

    /// Ids no other suite uses: suites run in parallel on one window tree,
    /// and the animator finds its windows by id.
    private func newWindow(_ n: UInt32, at rect: Rect) -> TestWindow {
        let window = TestWindow.new(id: 7700 + n, parent: Workspace.get(byName: "a").rootTilingContainer)
        WindowAnimator.shared.animateBatch([(window: window, from: nil, to: rect)])
        return window
    }

    /// The window glides: every display frame puts it further along, never
    /// past the target, and the last frame is the full write of the target.
    @Test func aWindowPassesThroughInBetweenFrames() throws {
        let window = newWindow(1, at: start)
        WindowAnimator.shared.animateBatch([(window: window, from: start, to: end)])

        var previousX = try #require(frame(window)).minX
        var inBetween = 0
        while fake.isAnimating {
            fake.advance(by: FakeWindowSystem.frameInterval)
            let now = try #require(frame(window))
            #expect(now.minX >= previousX && now.minX <= end.topLeftX)
            #expect(now.width >= start.width && now.width <= end.width)
            if now.minX > start.topLeftX, now.minX < end.topLeftX { inBetween += 1 }
            previousX = now.minX
        }
        #expect(inBetween >= 2)
        #expect(frame(window) == CGRect(x: 300, y: 0, width: 700, height: 600))
        #expect(!WindowAnimator.shared.animatingIds.contains(window.windowId))
        #expect(window.frameWrites.count == 2) // the first placement, the final frame
    }

    /// Two columns trading width: their shared edge is the same pixel in
    /// every frame, neither open nor overlapping.
    @Test func neighboursKeepTheirSharedEdgeInEveryFrame() throws {
        let left = newWindow(1, at: Rect(topLeftX: 0, topLeftY: 0, width: 500, height: 600))
        let right = newWindow(2, at: Rect(topLeftX: 500, topLeftY: 0, width: 500, height: 600))
        WindowAnimator.shared.animateBatch([
            (window: left, from: Rect(topLeftX: 0, topLeftY: 0, width: 500, height: 600), to: Rect(topLeftX: 0, topLeftY: 0, width: 733.3, height: 600)),
            (window: right, from: Rect(topLeftX: 500, topLeftY: 0, width: 500, height: 600), to: Rect(topLeftX: 733.3, topLeftY: 0, width: 266.7, height: 600)),
        ])
        var frames = 0
        while fake.isAnimating {
            fake.advance(by: FakeWindowSystem.frameInterval)
            let (l, r) = (try #require(frame(left)), try #require(frame(right)))
            #expect(l.maxX == r.minX)
            #expect(r.maxX == 1000)
            frames += 1
        }
        #expect(frames > 2)
    }

    /// The app answers every frame: a window with a minimum size stops at
    /// it while the spring goes on below it.
    @Test func everyFrameMeetsTheAppsMinimumSize() throws {
        let window = newWindow(1, at: Rect(topLeftX: 0, topLeftY: 0, width: 800, height: 600))
        fake.updateWindow(window.windowId) { $0.minSize = CGSize(width: 600, height: 0) }
        WindowAnimator.shared.animateBatch([(window: window, from: Rect(topLeftX: 0, topLeftY: 0, width: 800, height: 600), to: Rect(topLeftX: 0, topLeftY: 0, width: 400, height: 600))])
        fake.runAnimations()
        #expect(window.animationFrames.contains { $0.width < 600 }) // what mur asked for
        #expect(try #require(frame(window)).width == 600) // what the app made of it
    }

    /// A slow app applies a frame after the display has moved on. The
    /// frame barrier holds the animation's clock for it, so it still plays
    /// every step, only later, and ends at the target.
    @Test func aSlowAppHoldsTheAnimationBack() throws {
        let fast = try playedFrames(latency: 0)
        setUpWorkspacesForTests()
        let slow = try playedFrames(latency: 0.05)
        #expect(slow.time > fast.time)
        #expect(slow.inBetween >= fast.inBetween - 1)
    }

    private func playedFrames(latency: TimeInterval) throws -> (time: TimeInterval, inBetween: Int) {
        fake.updateApp(TestApp.shared.pid) { $0.frameLatency = latency }
        let window = newWindow(1, at: start)
        WindowAnimator.shared.animateBatch([(window: window, from: start, to: end)])
        fake.advance(by: FakeWindowSystem.frameInterval)
        if latency > FakeWindowSystem.frameInterval {
            // Written, not applied yet: the window is still where it was.
            #expect(frame(window)?.minX == start.topLeftX)
        }
        let began = fake.now
        var seen: Set<CGFloat> = []
        while fake.isAnimating, fake.now - began < 2 {
            fake.advance(by: FakeWindowSystem.frameInterval)
            if let x = frame(window)?.minX, x > start.topLeftX, x < end.topLeftX { seen.insert(x) }
        }
        fake.runAnimations()
        #expect(frame(window) == CGRect(x: 300, y: 0, width: 700, height: 600))
        return (fake.now - began, seen.count)
    }

    /// Through the layout: a column closes and the survivor grows to fill
    /// the screen, through frames in between, as on screen.
    @Test func aLayoutPassAnimatesTheSurvivorOfAClose() async throws {
        let a = Workspace.get(byName: "a")
        let survivor = TestWindow.new(id: 7701, parent: a.rootTilingContainer)
        let closing = TestWindow.new(id: 7702, parent: a.rootTilingContainer)
        a.stackingLayout.place(7701, at: .soleSlot(lane: 0))
        a.stackingLayout.place(7702, at: .soleSlot(lane: 1))
        try await a.layoutWorkspace()
        let before = try #require(frame(survivor))

        closing.closeAxWindow()
        try await a.layoutWorkspace()
        let target = try #require(survivor.lastAppliedLayoutPhysicalRect)
        #expect(target.width > before.width)
        #expect(frame(survivor) == before) // nothing has moved yet: no frame has passed

        fake.advance(by: 2 * FakeWindowSystem.frameInterval)
        let midway = try #require(frame(survivor))
        #expect(midway.width > before.width && midway.width < target.width)

        fake.runAnimations()
        #expect(frame(survivor) == CGRect(x: target.topLeftX, y: target.topLeftY, width: target.width, height: target.height))
    }
}
