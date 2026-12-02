@testable import AppBundle
import AppKit
import os

/// mur — macOS as the fast test suite sees it: apps, windows, the window
/// server, the process table, the mouse. It answers the `WindowSystem`
/// calls the way the real system does, and models the real system's
/// quirks, each one observed somewhere (the note on each says where), so a
/// bug caused by how macOS or an app behaves can be reproduced here first.
/// `RealWindowSystemTest` runs the same scenarios against macOS, so where
/// the fake and the real system part ways, a test fails.
///
/// Deterministic: nothing happens on its own. What the real system does a
/// moment later (deliver notifications, list a new window in the window
/// server) happens on `settle()`.
///
/// Modelled quirks:
/// - **A frame write is answered by the app** (`setAxFrame`): it is
///   clamped to the window's minimum size (Spotify won't go below ~800pt
///   wide; AGENTS.md "A window's minimum size wins") and snapped down to
///   the app's size steps (a terminal keeps whole rows and columns), with
///   no error either way. The write succeeds and the read gives what the
///   app made of it. Verified by `RealWindowSystemTest`.
/// - **Every change is echoed** as `AXResized` / `AXMoved`, later
///   (`settle()`), and only for what changed: a size write that keeps the
///   top-left posts no `AXMoved`, a write of the frame the window already
///   has posts nothing. A snapping app posts `AXResized` twice, once for
///   the size it was given and once for its own correction. Measured with
///   `MurTestWindows`; mur's `echoSpan` exists to ignore these.
/// - **An app can stop answering** (`setResponsive(false)`): every AX
///   call then fails with `cannotComplete`, while the app is still
///   running, listed, and its windows still drawn (a hung Preview, an
///   indexing IntelliJ; AGENTS.md "Bound every AX wait"). Before it
///   fails, a read takes AX's messaging timeout (`answerDelay`).
/// - **`AXUIElementDestroyed` per window is unreliable**
///   (`deliversWindowDestroyed: false`): some apps never post it on the
///   window's element; the app element's one always comes (AGENTS.md,
///   "Window destruction is also subscribed on the application element").
///   A destroyed element can't name its window: the event's id is nil.
/// - **A hover bubble's element comes and goes under one window id**
///   (`destroyAxElement` / `recreateAxElement`): Brave's link-hover URL
///   bubble is an `AXHelpTag`, and Brave destroys its element on every
///   hide; asked in between, AX can't find it while the window id lives on
///   (`MacApp.getAxUiElementWindowType`).
/// - **The window server lags Accessibility for a new window**: AX lists
///   it at once, `CGWindowListCopyWindowInfo` only after `settle()` (the
///   bubble's size was unknown when mur asked; AGENTS.md, SmallWindows).
/// - **Ghosts** (`drawing`): a window AX lists that the window server draws
///   transparent and 0×0 (Dimify's closed settings window), or doesn't list
///   at all (`GhostWindows.swift`).
/// - **Minimized and hidden windows** stay in AX's list but leave the
///   screen: the window server keeps them, off screen (`minimize`,
///   `hideApp`). A closed window leaves both (an NSWindow kept after its
///   close stays in the window server's list, off screen: on screen is
///   what the scenarios check).
final class FakeWindowSystem: WindowSystem, @unchecked Sendable {
    static let shared = FakeWindowSystem()

    struct App {
        var parentPid: pid_t?
        var arguments: [String]?
        /// LaunchServices' answer: `nil` when it can't be asked.
        var hasParentApp: Bool?
        var isRunning = true
        var isResponsive = true
        /// How long the app takes to answer a read (`TestWindow.title`).
        /// A hung app holds each Accessibility read for AX's messaging
        /// timeout (~6s by default) before it fails, and a wedged one never
        /// answers: mur's save sweep waited on every such read in turn.
        var answerDelay: Duration?
        var isHidden = false
        var deliversWindowDestroyed = true
        /// The app's own size steps: a terminal's cell. Sizes snap down to them.
        var sizeStep: CGSize?
    }

    enum Drawing: Equatable {
        case normal
        /// Drawn fully transparent at 0×0 (Dimify).
        case transparentZeroSize
        /// No window-server entry at all.
        case unlisted
    }

    struct FakeWindow {
        let windowId: UInt32
        let pid: pid_t
        var role: String? = kAXWindowRole
        var subrole: String? = kAXStandardWindowSubrole
        var title: String?
        var frame: CGRect?
        var minSize: CGSize = .zero
        var isMinimized = false
        var isFullscreen = false
        var hasAxElement = true
        var drawing: Drawing = .normal
        var layer = 0
        /// Not yet in the window server's list: see the class note.
        var isListedByWindowServer = false
    }

    fileprivate struct Observer {
        let pid: pid_t
        let elements: Set<AxObservedElement>
        let handler: @Sendable (AxEvent) -> Void
    }

    fileprivate struct State {
        var apps: [pid_t: App] = [:]
        var windows: [UInt32: FakeWindow] = [:]
        var windowOrder: [UInt32] = []
        var observers: [UUID: Observer] = [:]
        var pending: [(handler: @Sendable (AxEvent) -> Void, event: AxEvent)] = []
        var windowServerListCount = 0
        let isTrusted = true
        let frontmostAppBundleId: String? = nil
        let screensHaveSeparateSpaces = true
        let isLeftMouseButtonDown = false
        let mouseLocation: CGPoint = .zero
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Forget every app, window and observer.
    func reset() { state.withLockUnchecked { $0 = State() } }

    /// How many times the window server's list was asked for (any scope).
    /// Each is a `CGWindowListCopyWindowInfo` call in the real system.
    var windowServerListCount: Int { state.withLockUnchecked { $0.windowServerListCount } }

    // MARK: The world: what apps, users and macOS do

    func addApp(pid: pid_t, parentPid: pid_t? = 1, hasParentApp: Bool? = true) {
        state.withLockUnchecked { $0.apps[pid] = App(parentPid: parentPid, hasParentApp: hasParentApp) }
    }

    func updateApp(_ pid: pid_t, _ change: (inout App) -> Void) {
        state.withLockUnchecked { state in
            guard var app = state.apps[pid] else { return }
            change(&app)
            state.apps[pid] = app
        }
    }

    /// A window the app opens: AX lists it now, the window server after `settle()`.
    func openWindow(_ window: FakeWindow) {
        state.withLockUnchecked { state in
            if state.windows[window.windowId] == nil { state.windowOrder.append(window.windowId) }
            state.windows[window.windowId] = window
            state.emit(.windowCreated, window.windowId, pid: window.pid)
        }
    }

    func updateWindow(_ windowId: UInt32, _ change: (inout FakeWindow) -> Void) {
        state.withLockUnchecked { state in
            guard var window = state.windows[windowId] else { return }
            change(&window)
            state.windows[windowId] = window
        }
    }


    /// The window closes: its element is destroyed (see `deliversWindowDestroyed`).
    func closeWindow(_ windowId: UInt32) {
        state.withLockUnchecked { state in
            guard let window = state.windows.removeValue(forKey: windowId) else { return }
            state.windowOrder.removeAll { $0 == windowId }
            state.emitDestroyed(pid: window.pid)
        }
    }

    func minimize(_ windowId: UInt32, _ value: Bool = true) {
        state.withLockUnchecked { state in
            guard var window = state.windows[windowId], window.isMinimized != value else { return }
            window.isMinimized = value
            state.windows[windowId] = window
            state.emit(value ? .miniaturized : .deminiaturized, windowId, pid: window.pid)
        }
    }

    func hideApp(_ pid: pid_t, _ value: Bool = true) { updateApp(pid) { $0.isHidden = value } }

    /// Brave hides its hover bubble: the element goes, the window id stays.
    func destroyAxElement(_ windowId: UInt32) {
        state.withLockUnchecked { state in
            guard var window = state.windows[windowId], window.hasAxElement else { return }
            window.hasAxElement = false
            state.windows[windowId] = window
            state.emitDestroyed(pid: window.pid)
        }
    }

    /// …and shows it again: a new element, the same window id.
    func recreateAxElement(_ windowId: UInt32) {
        updateWindow(windowId) { $0.hasAxElement = true }
    }

    func setResponsive(_ pid: pid_t, _ value: Bool) { updateApp(pid) { $0.isResponsive = value } }

    func answerDelay(_ pid: pid_t) -> Duration? { state.withLockUnchecked { $0.apps[pid]?.answerDelay } }

    /// What the real system does a moment later: the window server catches
    /// up with new windows and the queued notifications are delivered.
    func settle() {
        let pending = state.withLockUnchecked { state in
            for id in state.windowOrder { state.windows[id]?.isListedByWindowServer = true }
            defer { state.pending = [] }
            return state.pending
        }
        for (handler, event) in pending { handler(event) }
    }

    // MARK: WindowSystem: Accessibility

    var isAccessibilityTrusted: Bool { state.withLockUnchecked { $0.isTrusted } }
    func requestAccessibilityTrust() -> Bool { isAccessibilityTrusted }

    func axWindowIds(pid: pid_t) throws(AxError) -> [UInt32] {
        let result: Result<[UInt32], AxError> = state.withLockUnchecked { state in
            if let error = state.axFailure(pid) { return .failure(error) }
            return .success(state.windowOrder.filter { state.windows[$0]?.pid == pid && state.windows[$0]?.hasAxElement == true })
        }
        return try result.get()
    }

    func axWindow(pid: pid_t, windowId: UInt32) throws(AxError) -> AxWindowInfo? {
        let result: Result<AxWindowInfo?, AxError> = state.withLockUnchecked { state in
            if let error = state.axFailure(pid) { return .failure(error) }
            guard let window = state.windows[windowId], window.pid == pid, window.hasAxElement else { return .success(nil) }
            return .success(AxWindowInfo(
                role: window.role,
                subrole: window.subrole,
                title: window.title,
                frame: window.frame,
                isMinimized: window.isMinimized,
                isFullscreen: window.isFullscreen,
            ))
        }
        return try result.get()
    }

    func setAxFrame(pid: pid_t, windowId: UInt32, topLeft: CGPoint?, size: CGSize?) throws(AxError) {
        let error: AxError? = state.withLockUnchecked { state in
            if let error = state.axFailure(pid) { return error }
            guard state.windows[windowId]?.hasAxElement == true else { return nil }
            if let size { state.resize(windowId, to: size) }
            guard let topLeft else { return nil }
            state.move(windowId, to: topLeft)
            if let size { state.resize(windowId, to: size) }
            return nil
        }
        if let error { throw error }
    }

    func observeAx(pid: pid_t, on elements: Set<AxObservedElement>, _ handler: @escaping @Sendable (AxEvent) -> Void) -> (any AxObservation)? {
        let id = UUID()
        let canObserve = state.withLockUnchecked { state in
            guard state.apps[pid] != nil else { return false }
            state.observers[id] = Observer(pid: pid, elements: elements, handler: handler)
            return true
        }
        return canObserve ? FakeObservation { [weak self] in self?.state.withLockUnchecked { _ = $0.observers.removeValue(forKey: id) } } : nil
    }

    // MARK: WindowSystem: window server

    func windowServerWindows(_ scope: WindowServerScope) -> [WindowServerWindow]? {
        state.withLockUnchecked { state in
            state.windowServerListCount += 1
            return state.windowOrder.compactMap { id -> WindowServerWindow? in
                guard let window = state.windows[id], window.isListedByWindowServer, window.drawing != .unlisted else { return nil }
                let isOnScreen = !window.isMinimized && state.apps[window.pid]?.isHidden != true
                switch scope {
                    case .all: break
                    case .onScreen: if !isOnScreen { return nil }
                    case .window(let only): if id != only { return nil }
                }
                let isGhost = window.drawing == .transparentZeroSize
                return WindowServerWindow(
                    windowId: id,
                    ownerPid: window.pid,
                    bounds: isGhost ? CGRect(origin: window.frame?.origin ?? .zero, size: .zero) : window.frame,
                    layer: window.layer,
                    alpha: isGhost ? 0 : 1,
                    isOnScreen: isOnScreen,
                )
            }
        }
    }

    // MARK: WindowSystem: processes

    func parentPid(of pid: pid_t) -> pid_t? { state.withLockUnchecked { $0.apps[pid]?.parentPid } }
    func processArguments(_ pid: pid_t) -> [String]? { state.withLockUnchecked { $0.apps[pid]?.arguments } }
    func isProcessRunning(_ pid: pid_t) -> Bool { state.withLockUnchecked { $0.apps[pid]?.isRunning == true } }
    func launchHasParentApp(pid: pid_t) -> Bool? { state.withLockUnchecked { $0.apps[pid]?.hasParentApp } }
    var frontmostAppBundleId: String? { state.withLockUnchecked { $0.frontmostAppBundleId } }

    // MARK: WindowSystem: screens and input

    var screensHaveSeparateSpaces: Bool { state.withLockUnchecked { $0.screensHaveSeparateSpaces } }
    var isLeftMouseButtonDown: Bool { state.withLockUnchecked { $0.isLeftMouseButtonDown } }
    var mouseLocation: CGPoint { state.withLockUnchecked { $0.mouseLocation } }
}

private final class FakeObservation: AxObservation, @unchecked Sendable {
    private let onStop: () -> Void
    init(_ onStop: @escaping () -> Void) { self.onStop = onStop }
    func stop() { onStop() }
}

extension FakeWindowSystem.State {
    fileprivate func axFailure(_ pid: pid_t) -> AxError? {
        guard let app = apps[pid], app.isRunning else { return .failed(AXError.invalidUIElement.rawValue) }
        return app.isResponsive ? nil : .cannotComplete
    }

    /// The app's answer to a size write: its minimum, then its steps.
    fileprivate mutating func resize(_ windowId: UInt32, to requested: CGSize) {
        guard var window = windows[windowId] else { return }
        var size = CGSize(width: max(requested.width, window.minSize.width), height: max(requested.height, window.minSize.height))
        let step = apps[window.pid]?.sizeStep
        let snapped = step.map { CGSize(width: ($0.width > 0 ? (size.width / $0.width).rounded(.down) * $0.width : size.width), height: ($0.height > 0 ? (size.height / $0.height).rounded(.down) * $0.height : size.height)) }
        let old = window.frame
        let origin = old?.origin ?? .zero
        if let snapped, snapped != size {
            // The app takes the size it was given, then corrects it: two echoes.
            if old?.size != size { emit(.resized, windowId, pid: window.pid) }
            size = snapped
        }
        window.frame = CGRect(origin: origin, size: size)
        windows[windowId] = window
        if old?.size != size { emit(.resized, windowId, pid: window.pid) }
    }

    fileprivate mutating func move(_ windowId: UInt32, to topLeft: CGPoint) {
        guard var window = windows[windowId] else { return }
        let old = window.frame
        window.frame = CGRect(origin: topLeft, size: old?.size ?? .zero)
        windows[windowId] = window
        if old?.origin != topLeft { emit(.moved, windowId, pid: window.pid) }
    }

    /// Window-created is the app element's notification, the rest the window's.
    fileprivate mutating func emit(_ notification: AxNotification, _ windowId: UInt32, pid: pid_t) {
        let element: AxObservedElement = notification == .windowCreated ? .app : .windows
        for observer in observers.values where observer.pid == pid && observer.elements.contains(element) {
            pending.append((observer.handler, AxEvent(notification: notification, windowId: windowId)))
        }
    }

    /// A destroyed element names no window. Subscribed on the app element,
    /// it always comes; on the window's own element, only from an app that
    /// is reliable about it. Subscribed on both, it comes once (measured).
    fileprivate mutating func emitDestroyed(pid: pid_t) {
        let reliable = apps[pid]?.deliversWindowDestroyed == true
        for observer in observers.values where observer.pid == pid {
            guard observer.elements.contains(.app) || reliable else { continue }
            pending.append((observer.handler, AxEvent(notification: .destroyed, windowId: nil)))
        }
    }
}
