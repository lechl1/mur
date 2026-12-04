import AppKit

/// mur — the sizes each window has been seen to refuse, learned by the
/// post-layout fill check (`scheduleFillCheck`): the smallest it accepts
/// (Spotify won't go below ~800px wide) and the largest it takes (a row it
/// stays shorter than). In points, as full sizes so they survive an
/// orientation change.
///
/// One store for every workspace, keyed by window: a limit belongs to the
/// window, not to where it is. It used to live on each workspace's
/// `StackingLayout`, so a window moved to another workspace lost it there
/// and overlapped its neighbour for the ~1.85s the fill check takes to
/// learn it again, and a closed window's limits were never dropped. Now
/// `MacWindow.garbageCollect` forgets them.
final class WindowSizeLimits {
    private(set) var minimumSizes: [WindowId: CGSize] = [:]
    /// `.infinity` where nothing is known.
    private(set) var maximumSizes: [WindowId: CGSize] = [:]

    /// Only ever raised by the fill check; a resize can lower it
    /// (`relearnMinimum`).
    func raiseMinimumSize(_ windowId: WindowId, to size: CGSize) {
        let old = minimumSizes[windowId] ?? .zero
        minimumSizes[windowId] = CGSize(width: max(old.width, size.width), height: max(old.height, size.height))
    }

    /// A resize asked the window again (`probeLearnedMinimums`) and it took
    /// less than its learned minimum along the lane axis (width in
    /// landscape, height in portrait): that component becomes `value`, 0
    /// for none.
    func relearnMinimum(_ windowId: WindowId, landscape: Bool, to value: CGFloat) {
        guard let old = minimumSizes[windowId] else { return }
        let new = landscape ? CGSize(width: value, height: old.height) : CGSize(width: old.width, height: value)
        minimumSizes[windowId] = new.width > 0 || new.height > 0 ? new : nil
    }

    /// When a resize last asked each window again (`probeLearnedMinimums`).
    var probedAt: [WindowId: Date] = [:]

    /// Only ever lowered.
    func lowerMaximumSize(_ windowId: WindowId, to size: CGSize) {
        let old = maximumSizes[windowId] ?? CGSize(width: CGFloat.infinity, height: .infinity)
        maximumSizes[windowId] = CGSize(width: min(old.width, size.width), height: min(old.height, size.height))
    }

    /// The window is gone.
    func forget(_ windowId: WindowId) {
        minimumSizes.removeValue(forKey: windowId)
        maximumSizes.removeValue(forKey: windowId)
        probedAt.removeValue(forKey: windowId)
    }

    func forgetAll() {
        minimumSizes = [:]
        maximumSizes = [:]
        probedAt = [:]
    }
}

/// What every workspace's layout honours (`Workspace.stackingLayout`).
@MainActor let windowSizeLimits = WindowSizeLimits()
