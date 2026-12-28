import AppKit

/// mur — A WINDOW THAT TAKES NO OTHER SIZE FLOATS, HOWEVER IT LOOKS.
///
/// `isFixedSizeHeuristic` reads a window made at one size from its buttons:
/// a disabled zoom button and no fullscreen button. TailRemote's window
/// (500x615) has its zoom button enabled and refuses every size anyway,
/// and System Settings and VS Code without native fullscreen look just the
/// same and do resize. So a standard window without a fullscreen button is
/// asked (`mayBeOfOneSize`): a point narrower and shorter, then a point
/// wider and taller, read back after each (the app answers before the
/// write returns), then its own size again. Taking neither on either axis,
/// it floats. A point is less than any app's step: an app snapping to steps
/// still changes on the narrower write.
enum SizeProbe {
    /// Whether the window refuses every size; nil when it can't be read.
    static func refusesEverySize(read: () -> CGSize?, write: (CGSize) -> Void) -> Bool? {
        guard let size = read() else { return nil }
        defer { write(size) }
        for delta: CGFloat in [-1, 1] {
            write(CGSize(width: size.width + delta, height: size.height + delta))
            guard let taken = read() else { return nil }
            if taken != size { return false }
        }
        return true
    }

    /// Over the window system, by pid and window id.
    static func refusesEverySize(_ system: any WindowSystem, pid: pid_t, windowId: UInt32) -> Bool? {
        refusesEverySize(
            read: { (try? system.axWindow(pid: pid, windowId: windowId))??.frame?.size },
            write: { try? system.setAxFrame(pid: pid, windowId: windowId, topLeft: nil, size: $0) },
        )
    }
}
