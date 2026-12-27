@testable import AppBundle
import AppKit

/// A window of `TestApp`, standing in for `MacWindow`. Its frame, title and
/// native state live in `FakeWindowSystem`, so what mur writes is answered
/// as the real system would answer it (a minimum size, an app's size steps,
/// echoes) and a test can change the window from outside, as an app or the
/// user would.
final class TestWindow: Window, CustomStringConvertible {
    @MainActor
    private init(_ id: UInt32, _ app: TestApp, _ parent: NonLeafTreeNodeObject, _ adaptiveWeight: CGFloat) {
        super.init(id: id, app, lastFloatingSize: nil, parent: parent, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
    }

    /// A window of `app` (`TestApp.shared` by default) titled `title`.
    @discardableResult
    @MainActor
    static func new(
        id: UInt32,
        parent: NonLeafTreeNodeObject,
        adaptiveWeight: CGFloat = 1,
        rect: Rect? = nil,
        app: TestApp = .shared,
        title: String? = nil,
    ) -> TestWindow {
        FakeWindowSystem.shared.openWindow(FakeWindowSystem.FakeWindow(
            windowId: id,
            pid: app.pid,
            title: title ?? "TestWindow(\(id))",
            frame: rect.map { CGRect(x: $0.topLeftX, y: $0.topLeftY, width: $0.width, height: $0.height) },
        ))
        let wi = TestWindow(id, app, parent, adaptiveWeight)
        app._windows.append(wi)
        return wi
    }

    nonisolated var description: String { "TestWindow(\(windowId))" }

    private var fake: FakeWindowSystem { FakeWindowSystem.shared }
    private var axInfo: AxWindowInfo? { try? fake.axWindow(pid: app.pid, windowId: windowId) }

    @MainActor
    override func nativeFocus() {
        let app = app as! TestApp
        appForTests = app
        app.focusedWindow = self
    }

    override func closeAxWindow() {
        fake.closeWindow(windowId)
        unbindFromParent()
    }

    /// How many times mur read the title.
    private(set) var titleReads = 0

    override var title: String {
        get async {
            titleReads += 1
            if let delay = fake.answerDelay(app.pid) { try? await Task.sleep(for: delay) }
            return axInfo?.title ?? description
        }
    }

    override var isMacosMinimized: Bool { get async { axInfo?.isMinimized == true } }
    override var isMacosFullscreen: Bool { get async { axInfo?.isFullscreen == true } }

    /// Runs (and is dropped) before the next frame read: an app slow to
    /// answer, so a test can act while the caller waits on it.
    var beforeNextAxRead: (@MainActor () async -> Void)?

    @MainActor override func getAxRect() async throws -> Rect? { // todo change to not Optional
        if let wait = beforeNextAxRead {
            beforeNextAxRead = nil
            await wait()
        }
        return axInfo?.frame.map { Rect(topLeftX: $0.minX, topLeftY: $0.minY, width: $0.width, height: $0.height) }
    }

    override func getAxSize() async throws -> CGSize? { axInfo?.frame?.size }

    /// Full frame writes, for the tests of what the layout writes.
    private(set) var frameWrites: [(CGPoint?, CGSize?)] = []

    override func setAxFrame(_ topLeft: CGPoint?, _ size: CGSize?) {
        frameChangedElsewhere()
        frameWrites.append((topLeft, size))
        fake.cancelAppThreadJobs(pid: app.pid, windowId: windowId)
        try? fake.setAxFrame(pid: app.pid, windowId: windowId, topLeft: topLeft, size: size)
    }

    /// In-between animation frames, as written (before the app answers them).
    private(set) var animationFrames: [Rect] = []

    /// As `MacWindow`: one size and one position write, on the app's thread
    /// (`FakeWindowSystem.onAppThread`), `landed` once it is applied.
    override func setAxFrameForAnimation(_ rect: Rect, sizeFirst: Bool, landed: @escaping @Sendable () -> Void) {
        frameChangedElsewhere()
        animationFrames.append(rect)
        let (pid, windowId) = (app.pid, windowId)
        let fake = fake
        // The animator writes frames from the main actor.
        MainActor.assumeIsolated {
            fake.onAppThread(pid: pid, windowId: windowId) {
                let frame = CGRect(x: rect.topLeftX, y: rect.topLeftY, width: rect.width, height: rect.height)
                try? fake.setAxFrameForAnimation(pid: pid, windowId: windowId, frame: frame, sizeFirst: sizeFirst)
                landed()
            }
        }
    }
}
