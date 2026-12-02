import AppKit
import Common
import Foundation
import QuartzCore

/// mur — spring-driven window animation (naru feel).
///
/// The layout computes ALL target rects first, then hands the whole set to
/// `animateBatch(_:)`. Each window runs its own critically-damped spring
/// (ζ = 1, no overshoot) on each of x, y, width and height, solved in closed
/// form (`Spring`). Windows that start together with no velocity follow the
/// same normalised curve, so every window of one operation (the source and
/// target columns of a move) starts and finishes in lockstep.
///
/// **Retargeting keeps velocity.** A window that gets a new target while it
/// is still moving starts a new spring from where it IS, at the speed it
/// HAS; the windows whose targets didn't change keep their springs. The
/// earlier shared clock restarted every animating window from rest whenever
/// any target changed: each retarget froze the whole group for a frame and
/// then re-accelerated it. A mouse resize retargets the neighbours on every
/// event, so they stuttered after the cursor instead of following it.
///
/// **Frames are cheap.** Display-synced (`CADisplayLink`, capped at 60 Hz:
/// every frame is an AX call into each app, and 120 Hz only doubled the
/// backlog of a slow one), unchanged rounded rects are skipped, and an
/// in-between frame is ONE size and ONE position write in the order that
/// keeps the window inside the space it moves through (`sizeFirst`). The
/// final frame uses the full size → position → size write.
///
/// **Edges are rounded, not origin and size.** Rounding x and width apart
/// put two windows that share an edge a pixel apart or a pixel over each
/// other, flickering from frame to frame (`snappedToPixels`).
///
/// **The windows of an animation move together** (a frame barrier). Every
/// app applies its frames on its own Accessibility thread, at its own pace:
/// the active app's window kept up while a slow app's frames piled up, each
/// cancelling the one before, so a resized window's column mates and
/// neighbours trailed behind it and then jumped. Now the animation clock
/// (`clock`) only advances once every animating window has applied its
/// last frame (`pending`, cleared by the frame's `landed`): a slow window
/// holds the others back instead of falling behind them. One app is waited
/// for at most `frameWait` per frame, so a hung app can't stall the rest.
///
/// **A mouse resize moves the neighbours at once.** The cursor drags one
/// edge of the window; a spring behind it left the next column trailing,
/// open or overlapping, until the cursor paused. While a mouse resize is in
/// progress every other window is written straight to its rect.
///
/// **Feedback guard.** Every frame we write fires an AX move/resize
/// notification, and the last one arrives after the animation has ended.
/// The observers consult `isDrivingFrame(_:)`, which also covers
/// `echoSpan` after our last write, so neither the animation nor its end
/// triggers a refresh that writes every window again.
///
/// **An unchanged frame isn't written.** A full refresh runs on every
/// mouse-up, focus change and command, and lays out every visible window:
/// each used to cost a read and three to five AX writes per window. A window
/// that isn't animating and whose target is the frame mur last wrote in full
/// (`Window.placedFrame`) is skipped. Any other write of mur's, and any move
/// or resize that isn't our own echo (`frameChangedElsewhere`), forgets that
/// frame, so a window something else moved is still put back.
@MainActor
final class WindowAnimator {
    static let shared = WindowAnimator()

    /// Master switch: `enable-window-animations` in the config. Off, every
    /// window is placed at once.
    static var enabled: Bool { config.enableWindowAnimations }

    /// Critically-damped spring, mass 1: settles in roughly 65 ms. Time
    /// scales with 1/√stiffness: 1800 (130 ms) was twice as slow.
    private static let stiffness: CGFloat = 7200
    /// Settle tolerance in px — below this on every component a mover is
    /// treated as already at its target.
    private static let settleEps: CGFloat = 0.75
    /// Hard cap so a stuck animation can never run forever.
    private static let maxDuration: TimeInterval = 1.0
    /// How long the notifications of a frame we wrote count as our own.
    private static let echoSpan: TimeInterval = 0.2
    /// When mur last wrote each window's frame outside an animation.
    private var lastWrite: [WindowId: TimeInterval] = [:]

    private var frames = FrameBarrier()
    private var clock: TimeInterval { frames.clock }

    private struct Anim {
        var spring: RectSpring
        /// On `clock`.
        let start: TimeInterval
        /// Real time, for `maxDuration`.
        let began: TimeInterval
    }
    private var anims: [WindowId: Anim] = [:]
    /// Last integer-rounded rect pushed to each window, so we skip a
    /// `setAxFrame` when a frame's rounded pixels are unchanged.
    private var lastApplied: [WindowId: Rect] = [:]
    private func same(_ a: Rect?, _ b: Rect) -> Bool { a.map { $0.isClose(to: b, eps: 0.5) } ?? false }
    /// Display-synced ticker (macOS 14+, type-erased to avoid an
    /// availability annotation on the stored property); `timer` is the
    /// macOS 13 fallback.
    private var displayLink: AnyObject?
    private var timer: Timer?

    /// Windows the animator is currently driving. The AX move/resize
    /// observers ignore notifications for these (via `isDrivingFrame`) so
    /// our own per-frame `setAxFrame`s don't cause refreshes.
    private(set) var animatingIds: Set<WindowId> = []

    private func now() -> TimeInterval { Date().timeIntervalSinceReferenceDate }

    /// Animate a whole set of windows to their (already-computed) targets.
    /// Every window's current position is read before any of them moves, so
    /// columns that swap animate past each other.
    func animateBatch(_ items: [(window: Window, from: Rect?, to: Rect)]) {
        let t0 = now()
        let c0 = clock
        guard Self.enabled else {
            for it in items {
                if anims[it.window.windowId] == nil, !frameNeedsWrite(placed: it.window.placedFrame, target: it.to) { continue }
                cancel(it.window.windowId)
                place(it.window, it.window.windowId, it.to, at: t0)
            }
            return
        }
        if currentlyResizedWithMouseWindowId != nil {
            for it in items { followMouse(it.window, from: it.from, to: it.to, at: t0) }
            return
        }
        var started: [(Window, WindowId)] = []
        for it in items {
            let wid = it.window.windowId
            let next: RectSpring
            if let a = anims[wid] {
                // Same target: let it run. New one: from here, at this speed.
                if a.spring.to.isClose(to: it.to, eps: Self.settleEps) { continue }
                next = a.spring.retargeted(to: it.to, at: CGFloat(c0 - a.start), stiffness: Self.stiffness)
            } else if let from = it.from {
                next = RectSpring(from: from, to: it.to)
            } else {
                place(it.window, wid, it.to, at: t0) // first placement
                continue
            }
            if next.isSettled(at: 0, stiffness: Self.stiffness, eps: Self.settleEps) {
                finish(wid, to: it.to, window: it.window)
                continue
            }
            anims[wid] = Anim(spring: next, start: c0, began: t0)
            animatingIds.insert(wid)
            started.append((it.window, wid))
        }
        guard !started.isEmpty else { return }
        for (window, wid) in started { step(window, wid, at: c0) }
        startTicker()
    }

    /// Stop driving `wid` (e.g. the user grabbed it with the mouse). Leaves
    /// the window wherever it currently is.
    func cancel(_ wid: WindowId) {
        anims[wid] = nil
        animatingIds.remove(wid)
        lastApplied[wid] = nil
        lastWrite[wid] = nil
        frames.forget(wid)
    }

    /// Whether the animator is ACTIVELY driving `wid`'s frame right now. The
    /// AX observers / auto-fit pre-pass use this to ignore the notifications
    /// caused by our own `setAxFrame`. SELF-HEALS a stale `animatingIds`
    /// entry (no live anim, or it has run past `maxDuration`) so a missed
    /// cleanup can't swallow a window's events until restart.
    func isDrivingFrame(_ wid: WindowId) -> Bool {
        if let t = lastWrite[wid] {
            if now() - t < Self.echoSpan { return true }
            lastWrite[wid] = nil
        }
        guard animatingIds.contains(wid) else { return false }
        guard let a = anims[wid], now() - a.began < Self.maxDuration else {
            anims[wid] = nil
            animatingIds.remove(wid)
            return false
        }
        return true
    }

    private func finish(_ wid: WindowId, to: Rect, window: Window) {
        anims[wid] = nil
        animatingIds.remove(wid)
        lastApplied[wid] = nil
        frames.forget(wid)
        place(window, wid, to, at: now())
    }

    /// The full size → position → size write, its echo ignored. Nothing to
    /// write if the window is still where mur last placed it.
    private func place(_ window: Window, _ wid: WindowId, _ to: Rect, at t: TimeInterval) {
        guard frameNeedsWrite(placed: window.placedFrame, target: to) else { return }
        lastWrite[wid] = t
        window.setAxFrame(to.topLeftCorner, to.size)
        window.placedFrame = to
    }

    /// mur wrote `wid`'s frame itself, outside the animator: its echo is ours.
    func wroteFrame(_ wid: WindowId) { lastWrite[wid] = now() }

    /// One frame of a mouse resize: the window goes straight to its rect,
    /// from wherever its spring had it, in one size and one position write.
    private func followMouse(_ window: Window, from: Rect?, to: Rect, at t: TimeInterval) {
        let wid = window.windowId
        let current = anims[wid].map { $0.spring.position(at: CGFloat(clock - $0.start), stiffness: Self.stiffness) } ?? from
        anims[wid] = nil
        animatingIds.remove(wid)
        frames.forget(wid)
        let r = to.snappedToPixels()
        if same(lastApplied[wid], r), current.map({ same($0, r) }) ?? false { return }
        lastApplied[wid] = r
        lastWrite[wid] = t
        window.setAxFrameForAnimation(r, sizeFirst: current.map { sizeFirst(from: $0, to: r) } ?? true, landed: {})
    }

    /// Advance one window to `c` on the clock: the final frame once it has
    /// settled.
    private func step(_ window: Window, _ wid: WindowId, at c: TimeInterval) {
        guard let a = anims[wid] else { return }
        let e = CGFloat(c - a.start)
        if now() - a.began >= Self.maxDuration || a.spring.isSettled(at: e, stiffness: Self.stiffness, eps: Self.settleEps) {
            finish(wid, to: a.spring.to, window: window)
            return
        }
        let r = a.spring.position(at: e, stiffness: Self.stiffness).snappedToPixels()
        let previous = lastApplied[wid]
        if same(previous, r) { return }
        lastApplied[wid] = r
        let frame = frames.wrote(wid, at: now())
        window.setAxFrameForAnimation(r, sizeFirst: previous.map { sizeFirst(from: $0, to: r) } ?? true) {
            DispatchQueue.main.async { MainActor.assumeIsolated { WindowAnimator.shared.frames.landed(wid, frame) } }
        }
    }

    private func startTicker() {
        if displayLink != nil || timer != nil { return }
        frames.resume(at: now())
        if #available(macOS 14.0, *), let screen = NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(onDisplayTick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    @objc private func onDisplayTick() { tick() }

    private func stopTicker() {
        if #available(macOS 14.0, *) { (displayLink as? CADisplayLink)?.invalidate() }
        displayLink = nil
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        frames.tick(at: now())
        for wid in Array(anims.keys) {
            guard let window = Window.get(byId: wid) else { cancel(wid); continue }
            // Switched off mid-flight (a config reload): straight there.
            if !Self.enabled, let a = anims[wid] { finish(wid, to: a.spring.to, window: window); continue }
            step(window, wid, at: clock)
        }
        if anims.isEmpty { stopTicker() }
    }
}

/// The animation clock behind the frame barrier (see `WindowAnimator`):
/// seconds of animation played, advancing with real time only while no
/// window is still applying its last frame. A window is waited for at most
/// `frameWait` per frame.
struct FrameBarrier {
    static let frameWait: TimeInterval = 0.1
    /// The longest step in one tick, so a held clock resumes where it
    /// stopped instead of jumping ahead.
    static let maxStep: TimeInterval = 1.0 / 30.0

    private(set) var clock: TimeInterval = 0
    private var lastTick: TimeInterval?
    /// The frames written but not yet applied: their number and when.
    private var pending: [WindowId: (frame: UInt64, since: TimeInterval)] = [:]
    private var count: UInt64 = 0

    /// The ticker starts (again) at `t`: time while it was stopped is not played.
    mutating func resume(at t: TimeInterval) { lastTick = t }

    mutating func tick(at t: TimeInterval) {
        let dt = lastTick.map { t - $0 } ?? 0
        lastTick = t
        if !isWaiting(at: t) { clock += min(max(0, dt), Self.maxStep) }
    }

    func isWaiting(at t: TimeInterval) -> Bool {
        pending.values.contains { t - $0.since < Self.frameWait }
    }

    /// A frame of `wid` was written at `t`; returns its number for `landed`.
    mutating func wrote(_ wid: WindowId, at t: TimeInterval) -> UInt64 {
        count += 1
        pending[wid] = (count, t)
        return count
    }

    /// Frame `frame` of `wid` is applied. An older frame's doesn't count.
    mutating func landed(_ wid: WindowId, _ frame: UInt64) {
        if pending[wid]?.frame == frame { pending[wid] = nil }
    }

    /// `wid` is no longer animated.
    mutating func forget(_ wid: WindowId) { pending[wid] = nil }
}

/// Whether a window not being animated needs the full write to reach
/// `target`: not when `placed`, the frame mur last wrote and nothing has
/// changed since (`Window.placedFrame`), already is it.
func frameNeedsWrite(placed: Rect?, target: Rect) -> Bool {
    placed.map { !$0.isClose(to: target, eps: 0.5) } ?? true
}

/// Whether an in-between frame from `a` to `b` writes the size before the
/// position: the order whose intermediate rect (old position + new size, or
/// new position + old size) stays inside the space the window moves
/// through. A window moving left while growing, its right edge fixed, would
/// otherwise poke out past that edge for a moment, over its neighbour.
func sizeFirst(from a: Rect, to b: Rect) -> Bool {
    let minX = min(a.minX, b.minX), maxX = max(a.maxX, b.maxX)
    let minY = min(a.minY, b.minY), maxY = max(a.maxY, b.maxY)
    let inside = a.minX + b.width <= maxX + 0.5 && a.minY + b.height <= maxY + 0.5
        && a.minX >= minX - 0.5 && a.minY >= minY - 0.5
    return inside
}

/// A critically-damped spring per rect component, in closed form: from a
/// displacement `x0` and a velocity `v0` at t = 0, the displacement at t is
/// `(x0 + (v0 + βx0)t)e^{-βt}` and the velocity `(v0 - β(v0 + βx0)t)e^{-βt}`,
/// with β = √stiffness.
struct RectSpring {
    let to: Rect
    /// Displacement from `to` at t = 0: x, y, width, height.
    let x0: [CGFloat]
    /// Velocity at t = 0, px/s.
    let v0: [CGFloat]

    init(from: Rect, to: Rect, velocity: [CGFloat] = [0, 0, 0, 0]) {
        self.to = to
        x0 = zip(from.components, to.components).map { $0 - $1 }
        v0 = velocity
    }

    func position(at t: CGFloat, stiffness: CGFloat) -> Rect {
        let beta = stiffness.squareRoot()
        let decay = exp(-beta * t)
        let c = to.components
        let p = (0 ..< 4).map { i in c[i] + (x0[i] + (v0[i] + beta * x0[i]) * t) * decay }
        return Rect(topLeftX: p[0], topLeftY: p[1], width: max(1, p[2]), height: max(1, p[3]))
    }

    func velocity(at t: CGFloat, stiffness: CGFloat) -> [CGFloat] {
        let beta = stiffness.squareRoot()
        let decay = exp(-beta * t)
        return (0 ..< 4).map { i in (v0[i] - beta * (v0[i] + beta * x0[i]) * t) * decay }
    }

    /// Where it is and how fast it goes at `t`, now heading for `target`.
    func retargeted(to target: Rect, at t: CGFloat, stiffness: CGFloat) -> RectSpring {
        RectSpring(from: position(at: t, stiffness: stiffness), to: target, velocity: velocity(at: t, stiffness: stiffness))
    }

    /// Within `eps` px of the target and slower than one px per frame.
    func isSettled(at t: CGFloat, stiffness: CGFloat, eps: CGFloat) -> Bool {
        let p = position(at: t, stiffness: stiffness)
        return p.isClose(to: to, eps: eps) && velocity(at: t, stiffness: stiffness).allSatisfy { abs($0) < 60 }
    }
}

extension Rect {
    fileprivate var components: [CGFloat] { [topLeftX, topLeftY, width, height] }

    func isClose(to b: Rect, eps: CGFloat) -> Bool {
        abs(topLeftX - b.topLeftX) < eps && abs(topLeftY - b.topLeftY) < eps
            && abs(width - b.width) < eps && abs(height - b.height) < eps
    }

    /// A size an AX read can trust. A window being reconfigured can report
    /// (next to) 0×0 for a moment; it is never a tile's real size.
    var isPlausibleWindowSize: Bool { width >= 20 && height >= 20 }

    /// Each EDGE to the nearest pixel, so windows sharing an edge round it
    /// the same way.
    func snappedToPixels() -> Rect {
        let x = topLeftX.rounded(), y = topLeftY.rounded()
        return Rect(topLeftX: x, topLeftY: y, width: (topLeftX + width).rounded() - x, height: (topLeftY + height).rounded() - y)
    }
}
