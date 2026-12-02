import AppKit
import Common

open class Window: TreeNode, Hashable {
    let windowId: UInt32
    let app: any AbstractApp
    var lastFloatingSize: CGSize?
    var isFullscreen: Bool = false
    var noOuterGapsInFullscreen: Bool = false
    var layoutReason: LayoutReason = .standard
    /// mur — the frame mur last wrote to this window in full
    /// (`WindowAnimator.place`) while nothing has moved or resized it since:
    /// any other write of mur's (`setAxFrame`, an animation frame) and any
    /// move or resize that isn't the echo of one (`frameChangedElsewhere`)
    /// clears it. A layout pass whose target is this frame writes nothing.
    var placedFrame: Rect?

    @MainActor
    init(id: UInt32, _ app: any AbstractApp, lastFloatingSize: CGSize?, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat, index: Int) {
        self.windowId = id
        self.app = app
        self.lastFloatingSize = lastFloatingSize
        super.init(parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static func get(byId windowId: UInt32) -> Window? { // todo make non optional
        isUnitTest
            ? Workspace.all.flatMap { $0.allLeafWindowsRecursive }.first(where: { $0.windowId == windowId })
            : MacWindow.allWindowsMap[windowId]
    }

    @MainActor
    func closeAxWindow() { die("Not implemented") }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(windowId)
    }

    func getAxSize() async throws -> CGSize? { die("Not implemented") }
    var title: String { get async throws { die("Not implemented") } }
    /// Current working directory (from the window's represented document
    /// URL). Non-nil for terminals with shell integration. See `getAxCwd`.
    var cwd: String? { get async throws { nil } }
    var isMacosFullscreen: Bool { get async throws { false } }
    var isMacosMinimized: Bool { get async throws { false } } // todo replace with enum MacOsWindowNativeState { normal, fullscreen, invisible }
    var isHiddenInCorner: Bool { die("Not implemented") }
    @MainActor
    func nativeFocus() { die("Not implemented") }
    func getAxRect() async throws -> Rect? { die("Not implemented") }
    func getCenter() async throws -> CGPoint? { try await getAxRect()?.center }

    func setAxFrame(_ topLeft: CGPoint?, _ size: CGSize?) { die("Not implemented") }
    /// mur — the window moved or resized and mur didn't do it (the app, the
    /// user, macOS): whatever mur knows of its frame is stale.
    func frameChangedElsewhere() { placedFrame = nil }
    /// mur — one in-between frame of an animation (`WindowAnimator`): a
    /// single size and position write, size first or not. The full
    /// `setAxFrame` writes the size twice, which an app redoes its layout for
    /// on every frame. `landed` runs once the frame is written.
    func setAxFrameForAnimation(_ rect: Rect, sizeFirst _: Bool, landed: @escaping @Sendable () -> Void) {
        setAxFrame(rect.topLeftCorner, rect.size)
        landed()
    }
}

enum LayoutReason: Equatable {
    case standard
    /// Reason for the cur temp layout is macOS native fullscreen, minimize, or hide
    case macos(prevParentKind: NonLeafTreeNodeKind)
}

extension Window {
    var isFloating: Bool { parent is Workspace } // todo drop. It will be a source of bugs when sticky is introduced

    @discardableResult
    @MainActor
    func bindAsFloatingWindow(to workspace: Workspace) -> BindingData? {
        bind(to: workspace, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
    }

    func asMacWindow() -> MacWindow { self as! MacWindow }
}
