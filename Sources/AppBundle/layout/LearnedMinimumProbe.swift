import AppKit
import Common

/// mur — a resize asks again the windows whose learned minimum holds it back.
///
/// The fill check (`scheduleFillCheck`) learns a minimum from a window that
/// stays bigger than its cell for ~1.5s, and only ever raises it. A window
/// that was busy for that long (Brave, while a window of it opened and closed
/// every second) is learned too wide, and its column then never gives the
/// room another column is grown into, by keys or mouse. So when a resize
/// finds a column held by a learned minimum (`heldByLearnedMinimums`), each
/// such window is sent the width the resize wants for it and read back: an
/// app answers a frame write at once, clamped to its real minimum (the fake
/// models this). Taking less than the learned minimum lowers it to what it
/// took, or drops it when it took all it was asked. A window that really
/// can't (Spotify) answers its minimum and nothing changes, on screen either.
/// Each window is asked at most once per `learnedMinimumProbeInterval`, so a
/// mouse drag pressing on it doesn't write it on every event.
let learnedMinimumProbeInterval: TimeInterval = 1

/// Asks each of `held` (window → the lane-axis extent the resize wants for
/// it, in points) to take that extent. True when a learned minimum came
/// down.
@MainActor
func probeLearnedMinimums(_ held: [WindowId: CGFloat], layout: StackingLayout, now: Date = .now) async -> Bool {
    let landscape = layout.shape.orientation == .landscape
    let limits = layout.sizeLimits
    var lowered = false
    for (windowId, wanted) in held.sorted(by: { $0.key < $1.key }) {
        if let last = limits.probedAt[windowId], now.timeIntervalSince(last) < learnedMinimumProbeInterval { continue }
        limits.probedAt[windowId] = now
        guard let window = Window.get(byId: windowId), !WindowAnimator.shared.isDrivingFrame(windowId),
              let rect = try? await window.getAxRect(), rect.isPlausibleWindowSize else { continue }
        let asked = landscape
            ? CGSize(width: wanted, height: rect.height)
            : CGSize(width: rect.width, height: wanted)
        window.setAxFrame(rect.topLeftCorner, asked)
        guard let answer = try? await window.getAxRect(), answer.isPlausibleWindowSize,
              let minimum = limits.minimumSizes[windowId] else { continue }
        let took = landscape ? answer.width : answer.height
        let learned = landscape ? minimum.width : minimum.height
        let tolerance: CGFloat = 2
        guard took < learned - tolerance else { continue }
        let relearned = took > wanted + tolerance ? took : 0
        limits.relearnMinimum(windowId, landscape: landscape, to: relearned)
        eprint("mur: window \(windowId) took \(Int(took))pt, under its learned minimum of \(Int(learned))pt: "
            + (relearned > 0 ? "now \(Int(relearned))pt" : "forgotten"))
        lowered = true
    }
    return lowered
}
