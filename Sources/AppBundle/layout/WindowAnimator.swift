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
@MainActor
final class WindowAnimator {
    static let shared = WindowAnimator()

    /// Master switch: `enable-window-animations` in the config. Off, every
    /// window is placed at once.
    static var enabled: Bool { config.enableWindowAnimations }

    /// Critically-damped spring, mass 1: settles in roughly 130 ms.
    private static let stiffness: CGFloat = 1800
    /// Settle tolerance in px — below this on every component a mover is
    /// treated as already at its target.
    private static let settleEps: CGFloat = 0.75
    /// Hard cap so a stuck animation can never run forever.
    private static let maxDuration: TimeInterval = 1.0
    /// How long the notifications of a frame we wrote count as our own.
    private static let echoSpan: TimeInterval = 0.2
    /// When mur last wrote each window's frame outside an animation.
    private var lastWrite: [WindowId: TimeInterval] = [:]

    private struct Anim {
        var spring: RectSpring
        let start: TimeInterval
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
        guard Self.enabled else {
            for it in items {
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
                next = a.spring.retargeted(to: it.to, at: CGFloat(t0 - a.start), stiffness: Self.stiffness)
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
            anims[wid] = Anim(spring: next, start: t0)
            animatingIds.insert(wid)
            started.append((it.window, wid))
        }
        guard !started.isEmpty else { return }
        for (window, wid) in started { step(window, wid, at: t0) }
        startTicker()
    }

    /// Stop driving `wid` (e.g. the user grabbed it with the mouse). Leaves
    /// the window wherever it currently is.
    func cancel(_ wid: WindowId) {
        anims[wid] = nil
        animatingIds.remove(wid)
        lastApplied[wid] = nil
        lastWrite[wid] = nil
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
        guard let a = anims[wid], now() - a.start < Self.maxDuration else {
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
        place(window, wid, to, at: now())
    }

    /// The full size → position → size write, its echo ignored.
    private func place(_ window: Window, _ wid: WindowId, _ to: Rect, at t: TimeInterval) {
        lastWrite[wid] = t
        window.setAxFrame(to.topLeftCorner, to.size)
    }

    /// One frame of a mouse resize: the window goes straight to its rect,
    /// from wherever its spring had it, in one size and one position write.
    private func followMouse(_ window: Window, from: Rect?, to: Rect, at t: TimeInterval) {
        let wid = window.windowId
        let current = anims[wid].map { $0.spring.position(at: CGFloat(t - $0.start), stiffness: Self.stiffness) } ?? from
        anims[wid] = nil
        animatingIds.remove(wid)
        let r = to.snappedToPixels()
        if same(lastApplied[wid], r), current.map({ same($0, r) }) ?? false { return }
        lastApplied[wid] = r
        lastWrite[wid] = t
        window.setAxFrameForAnimation(r, sizeFirst: current.map { sizeFirst(from: $0, to: r) } ?? true)
    }

    /// Advance one window to time `t`: the final frame once it has settled.
    private func step(_ window: Window, _ wid: WindowId, at t: TimeInterval) {
        guard let a = anims[wid] else { return }
        let e = CGFloat(t - a.start)
        if t - a.start >= Self.maxDuration || a.spring.isSettled(at: e, stiffness: Self.stiffness, eps: Self.settleEps) {
            finish(wid, to: a.spring.to, window: window)
            return
        }
        let r = a.spring.position(at: e, stiffness: Self.stiffness).snappedToPixels()
        let previous = lastApplied[wid]
        if same(previous, r) { return }
        lastApplied[wid] = r
        window.setAxFrameForAnimation(r, sizeFirst: previous.map { sizeFirst(from: $0, to: r) } ?? true)
    }

    private func startTicker() {
        if displayLink != nil || timer != nil { return }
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
        let t = now()
        for wid in Array(anims.keys) {
            guard let window = Window.get(byId: wid) else { cancel(wid); continue }
            // Switched off mid-flight (a config reload): straight there.
            if !Self.enabled, let a = anims[wid] { finish(wid, to: a.spring.to, window: window); continue }
            step(window, wid, at: t)
        }
        if anims.isEmpty { stopTicker() }
    }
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
