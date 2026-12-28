import AppKit

/// mur — A WINDOW THAT CAN'T TAKE ITS CELL'S WIDTH OR HEIGHT FLOATS,
/// HOWEVER IT LOOKS.
///
/// `isFixedSizeHeuristic` reads a window made at one size from its buttons:
/// a disabled zoom button and no fullscreen button. TailRemote's window has
/// its zoom button enabled, is 500pt wide whatever it is asked, and takes
/// heights from about 565 to 665: it took a row of a column it couldn't
/// fill. System Settings and VS Code without native fullscreen have the
/// same buttons, so no attribute tells them apart. A standard window
/// without a fullscreen button (`mayBeOfOneSize`) is asked: `nudge` points
/// smaller on both axes, then larger, read back after each (the app answers
/// before the write returns), then its own size again. An axis that moved
/// by no more than `tolerance` either way is fixed, and a window fixed on
/// either axis can't fill a cell: it floats. A nudge is larger than any
/// app's step, so a terminal snapping to its grid still moves.
enum SizeProbe {
    static let nudge: CGFloat = 32
    /// TailRemote's height took ±1pt and nothing more past its range.
    static let tolerance: CGFloat = 2

    /// Whether the window is fixed on its width or its height; nil when
    /// it can't be read.
    static func isFixedOnAnAxis(read: () -> CGSize?, write: (CGSize) -> Void) -> Bool? {
        guard let size = read() else { return nil }
        defer { write(size) }
        var widthMoves = false, heightMoves = false
        for delta in [-nudge, nudge] {
            write(CGSize(width: size.width + delta, height: size.height + delta))
            guard let taken = read() else { return nil }
            widthMoves = widthMoves || abs(taken.width - size.width) > tolerance
            heightMoves = heightMoves || abs(taken.height - size.height) > tolerance
        }
        return !(widthMoves && heightMoves)
    }

    /// Over the window system, by pid and window id.
    static func isFixedOnAnAxis(_ system: any WindowSystem, pid: pid_t, windowId: UInt32) -> Bool? {
        isFixedOnAnAxis(
            read: { (try? system.axWindow(pid: pid, windowId: windowId))??.frame?.size },
            write: { try? system.setAxFrame(pid: pid, windowId: windowId, topLeft: nil, size: $0) },
        )
    }
}
