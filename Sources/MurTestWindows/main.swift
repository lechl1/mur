import AppKit

// mur's real-OS test suite (`RealWindowSystemTest`) opens its windows here,
// in a process of its own, so it never reads or writes a window of the
// user's. A background-only app (the test runs it from a bundle that says
// `LSBackgroundOnly`): it can't activate, so focus stays where the user has
// it, and a mur running on the machine never registers it. As an accessory
// app it could activate when it started, and a running mur then tiled its
// windows, moving the user's to make room. No close button either: the test
// closes a window through stdin.
//
// One argument per window: `title:x,y,width,height[:minWidth,minHeight[:stepWidth,stepHeight[:maxWidth,maxHeight]]]`,
// in Accessibility coordinates (the main screen's top-left is 0,0). `step`
// makes the window snap its size down to whole steps after every resize, as
// a terminal snaps to its rows and columns. Commands come on stdin, one per
// line: `open` opens them (the test first checks this process is a
// background-only app) and prints `ready <windowId>…`; `close <windowId>` closes
// one, as the app would. Quits when its stdin closes (the test is done, or
// died).

struct Spec {
    let title: String
    let frame: CGRect
    let minSize: CGSize?
    let step: CGSize?
    let maxSize: CGSize?

    init?(_ arg: String) {
        let parts = arg.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        func numbers(_ index: Int) -> [CGFloat]? {
            guard parts.count > index else { return nil }
            let values = parts[index].split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
            return values.isEmpty ? nil : values
        }
        guard let frame = numbers(1), frame.count == 4 else { return nil }
        title = parts[0]
        self.frame = CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
        minSize = numbers(2).flatMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
        step = numbers(3).flatMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
        maxSize = numbers(4).flatMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
    }
}

/// Snaps every resize down to whole steps, as a terminal does to its grid.
@MainActor
final class SnappingDelegate: NSObject, NSWindowDelegate {
    let step: CGSize
    private var snapping = false

    init(step: CGSize) { self.step = step }

    func windowDidResize(_ notification: Notification) {
        guard !snapping, let window = notification.object as? NSWindow else { return }
        var frame = window.frame
        let width = (frame.width / step.width).rounded(.down) * step.width
        let height = (frame.height / step.height).rounded(.down) * step.height
        guard width != frame.width || height != frame.height else { return }
        frame.origin.y += frame.height - height // keep the top edge where it is
        frame.size = CGSize(width: width, height: height)
        snapping = true
        window.setFrame(frame, display: true)
        snapping = false
    }
}

/// A window's delegate is weak: these live as long as the process.
@MainActor enum Kept {
    static var delegates: [SnappingDelegate] = []
}

@MainActor
func openWindows() -> [NSWindow] {
    let screenHeight = NSScreen.screens.first?.frame.height ?? 0
    var windows: [NSWindow] = []
    for spec in CommandLine.arguments.dropFirst().compactMap(Spec.init) {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = spec.title
        if let minSize = spec.minSize { window.minSize = minSize }
        if let maxSize = spec.maxSize { window.maxSize = maxSize }
        if let step = spec.step {
            let delegate = SnappingDelegate(step: step)
            Kept.delegates.append(delegate)
            window.delegate = delegate
        }
        // Cocoa's origin is the bottom-left of the main screen.
        window.setFrame(CGRect(x: spec.frame.minX, y: screenHeight - spec.frame.maxY, width: spec.frame.width, height: spec.frame.height), display: true)
        window.orderFrontRegardless()
        windows.append(window)
    }
    return windows
}

@MainActor
func run(_ command: String) {
    let words = command.split(separator: " ")
    switch words.first {
        case "open":
            let windows = openWindows()
            print("ready " + windows.map { String($0.windowNumber) }.joined(separator: " "))
            unsafe fflush(stdout)
        case "close":
            let id = words.dropFirst().first.flatMap { Int($0) }
            NSApplication.shared.windows.first { $0.windowNumber == id }?.close()
        default: break
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    FileHandle.standardInput.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { exit(0) }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for line in lines { run(line) }
            }
        }
    }
    app.run()
}
