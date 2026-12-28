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
/// - **Animations run on a clock and play out in frames** (`now`,
///   `startFrameTicker`, `advance(by:)`): the real `WindowAnimator` drives
///   the fake windows frame by frame, at 60 Hz of the fake's clock, so a
///   test sees a window halfway through its move, where the real screen
///   would show it. An in-between frame is one size and one position write
///   (`setAxFrameForAnimation`), each answered by the app (minimum, steps)
///   and echoed, as on macOS.
/// - **An app applies frames on its own thread, at its own pace**
///   (`App.frameLatency`, `onAppThread`): `MacApp` writes a window's frames
///   on the app's AX thread, a newer frame cancelling one not yet written.
///   A slow app (Brave, IntelliJ) took longer than a display frame, and its
///   windows trailed the active app's (AGENTS.md, "The windows of an
///   animation move together"; `FrameBarrier`).
/// - **Apps come and go as NSWorkspace says** (`launchApp`, `quitApp`,
///   `activateApp`, `hideApp`): each posts its `WorkspaceEvent` a moment
///   later (`settle()`), as NSWorkspace's notifications arrive on the main
///   queue after the fact. A quitting app's windows close with it (each
///   element destroyed); it stays known as terminated (`isTerminated`),
///   out of `runningApps`, and its process is gone (`isProcessRunning`).
///   An app added with `addApp` was running before mur: no event. Only an
///   app LaunchServices started has a `launchDate` (`launchApp`).
///   `RealWindowSystemTest` verifies with `MurTestWindows` how an app is
///   described and that its process and windows go when it quits; not the
///   events, which NSWorkspace sends only to an app (the test process is
///   none). They are modelled on AppKit's documentation and the daemon,
///   whose refresh each starts (`GlobalObserver`).
final class FakeWindowSystem: WindowSystem, @unchecked Sendable {
    static let shared = FakeWindowSystem()

    struct App {
        var bundleId: String?
        var name: String?
        /// When it started; mur compares it with the wall clock.
        var launchDate: Date? = nil
        var activationPolicy: NSApplication.ActivationPolicy = .regular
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
        /// How long the app's AX thread takes to apply a frame of an
        /// animation, on the fake's clock. 0: before the call returns.
        var frameLatency: TimeInterval = 0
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
        /// Larger sizes are refused (`NSWindow.maxSize`); min = max is a
        /// window of one size (TailRemote's, whose zoom button is enabled).
        var maxSize: CGSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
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

    /// Work queued on an app's AX thread, due on the fake's clock.
    fileprivate struct AppThreadJob {
        let pid: pid_t
        let windowId: UInt32
        let due: TimeInterval
        let work: @MainActor () -> Void
    }

    fileprivate struct State {
        var apps: [pid_t: App] = [:]
        /// Launch order, as `runningApplications` lists them.
        var appOrder: [pid_t] = []
        var frontmostPid: pid_t?
        var workspaceObservers: [UUID: @Sendable (WorkspaceEvent) -> Void] = [:]
        var workspacePending: [WorkspaceEvent] = []
        var windows: [UInt32: FakeWindow] = [:]
        var windowOrder: [UInt32] = []
        var observers: [UUID: Observer] = [:]
        var pending: [(handler: @Sendable (AxEvent) -> Void, event: AxEvent)] = []
        var windowServerListCount = 0
        /// The fake's clock. Starts at an arbitrary instant, moves only on `advance(by:)`.
        var now: TimeInterval = 1_000_000
        var appThreadJobs: [AppThreadJob] = []
        var tickers: [ObjectIdentifier: FakeFrameTicker] = [:]
        let isTrusted = true
        let screensHaveSeparateSpaces = true
        var isScreenLocked = false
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

    /// An app that was running before mur: no `launched` event.
    func addApp(
        pid: pid_t,
        parentPid: pid_t? = 1,
        hasParentApp: Bool? = true,
        bundleId: String? = nil,
        activationPolicy: NSApplication.ActivationPolicy = .regular,
        launchDate: Date? = nil,
    ) {
        state.withLockUnchecked { state in
            if state.apps[pid] == nil { state.appOrder.append(pid) }
            state.apps[pid] = App(
                bundleId: bundleId, name: bundleId, launchDate: launchDate,
                activationPolicy: activationPolicy, parentPid: parentPid, hasParentApp: hasParentApp,
            )
        }
    }

    /// An app starts now (`open`, the Dock, a terminal): `launched` follows.
    /// Started through LaunchServices it has a `launchDate`; started as a
    /// plain process (`Process`, `posix_spawn`, as the real suite starts
    /// `MurTestWindows`) it has none: pass `nil` (measured).
    func launchApp(
        pid: pid_t,
        bundleId: String?,
        parentPid: pid_t? = 1,
        hasParentApp: Bool? = true,
        activationPolicy: NSApplication.ActivationPolicy = .regular,
        launchDate: Date? = .now,
    ) {
        addApp(pid: pid, parentPid: parentPid, hasParentApp: hasParentApp, bundleId: bundleId, activationPolicy: activationPolicy, launchDate: launchDate)
        state.withLockUnchecked { $0.workspacePending.append(.launched(pid: pid, bundleId: bundleId)) }
    }

    /// The app quits (⌘Q, a crash, depot replacing it): its windows close
    /// with it, then `terminated`.
    func quitApp(_ pid: pid_t) {
        state.withLockUnchecked { state in
            guard var app = state.apps[pid], app.isRunning else { return }
            for id in state.windowOrder where state.windows[id]?.pid == pid {
                state.windows.removeValue(forKey: id)
                state.emitDestroyed(pid: pid)
            }
            state.windowOrder.removeAll { state.windows[$0] == nil }
            app.isRunning = false
            state.apps[pid] = app
            if state.frontmostPid == pid { state.frontmostPid = nil }
            state.workspacePending.append(.terminated(pid: pid, bundleId: app.bundleId))
        }
    }

    /// The app comes to the front: `activated`.
    func activateApp(_ pid: pid_t) {
        state.withLockUnchecked { state in
            guard let app = state.apps[pid], app.isRunning, state.frontmostPid != pid else { return }
            state.frontmostPid = pid
            state.workspacePending.append(.activated(pid: pid, bundleId: app.bundleId))
        }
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

    /// ⌘H, or shown again: `hidden` / `unhidden`.
    func hideApp(_ pid: pid_t, _ value: Bool = true) {
        state.withLockUnchecked { state in
            guard var app = state.apps[pid], app.isHidden != value else { return }
            app.isHidden = value
            state.apps[pid] = app
            state.workspacePending.append(value ? .hidden(pid: pid, bundleId: app.bundleId) : .unhidden(pid: pid, bundleId: app.bundleId))
        }
    }

    /// The user goes away (the lock screen, the screensaver, the displays
    /// sleeping) or comes back: `away` / `back`. Locking also sets
    /// `isScreenLocked`.
    func setAway(_ reason: AwayReason, _ value: Bool = true) {
        state.withLockUnchecked { state in
            if reason == .screenLocked { state.isScreenLocked = value }
            state.workspacePending.append(value ? .away(reason) : .back(reason))
        }
    }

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

    /// Runs `work` on the app's AX thread for this window: at once if the
    /// app applies frames without delay, else once the fake's clock has
    /// passed its `frameLatency`. A newer job for the same window cancels
    /// one not yet run, as `MacApp`'s `setFrameJobs` do.
    @MainActor
    func onAppThread(pid: pid_t, windowId: UInt32, _ work: @escaping @MainActor () -> Void) {
        let latency = state.withLockUnchecked { state in
            state.appThreadJobs.removeAll { $0.pid == pid && $0.windowId == windowId }
            let latency = state.apps[pid]?.frameLatency ?? 0
            if latency > 0 { state.appThreadJobs.append(AppThreadJob(pid: pid, windowId: windowId, due: state.now + latency, work: work)) }
            return latency
        }
        if latency <= 0 { work() }
    }

    /// A write of the window's whole frame: `MacApp.setAxFrame` cancels the
    /// animation frame still waiting on the app's thread, which would
    /// otherwise land after it and leave the window short of its target.
    func cancelAppThreadJobs(pid: pid_t, windowId: UInt32) {
        state.withLockUnchecked { $0.appThreadJobs.removeAll { $0.pid == pid && $0.windowId == windowId } }
    }

    /// One display frame, at 60 Hz.
    static let frameInterval: TimeInterval = 1.0 / 60.0

    /// Time passes: frame by frame, the apps apply what is due on their
    /// threads, then every frame ticker (the animator) runs.
    @MainActor
    func advance(by seconds: TimeInterval) {
        var left = seconds
        while left > 1e-9 {
            let dt = min(Self.frameInterval, left)
            left -= dt
            let (due, tickers) = state.withLockUnchecked { state in
                state.now += dt
                let now = state.now
                let due = state.appThreadJobs.filter { $0.due <= now + 1e-9 }
                state.appThreadJobs.removeAll { $0.due <= now + 1e-9 }
                return (due, Array(state.tickers.values))
            }
            for job in due { job.work() }
            for ticker in tickers { ticker.onFrame() }
        }
    }

    /// Time passes until no animation runs, at most `limit`.
    @MainActor
    func runAnimations(limit: TimeInterval = 2) {
        var spent: TimeInterval = 0
        while spent < limit, state.withLockUnchecked({ !$0.tickers.isEmpty || !$0.appThreadJobs.isEmpty }) {
            advance(by: Self.frameInterval)
            spent += Self.frameInterval
        }
    }

    /// Whether an animation's frames are still being played.
    var isAnimating: Bool { state.withLockUnchecked { !$0.tickers.isEmpty } }

    /// What the real system does a moment later: the window server catches
    /// up with new windows and the queued notifications are delivered.
    func settle() {
        let (pending, workspace) = state.withLockUnchecked { state in
            for id in state.windowOrder { state.windows[id]?.isListedByWindowServer = true }
            defer {
                state.pending = []
                state.workspacePending = []
            }
            let workspace = state.workspacePending.flatMap { event in state.workspaceObservers.values.map { ($0, event) } }
            return (state.pending, workspace)
        }
        for (handler, event) in pending { handler(event) }
        for (handler, event) in workspace { handler(event) }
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

    func setAxFrameForAnimation(pid: pid_t, windowId: UInt32, frame: CGRect, sizeFirst: Bool) throws(AxError) {
        let error: AxError? = state.withLockUnchecked { state in
            if let error = state.axFailure(pid) { return error }
            guard state.windows[windowId]?.hasAxElement == true else { return nil }
            if sizeFirst { state.resize(windowId, to: frame.size) }
            state.move(windowId, to: frame.origin)
            if !sizeFirst { state.resize(windowId, to: frame.size) }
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

    // MARK: WindowSystem: running applications

    var runningApps: [any RunningApp] {
        state.withLockUnchecked { state in state.appOrder.filter { state.apps[$0]?.isRunning == true } }
            .map { FakeRunningApp(self, pid: $0) }
    }

    func runningApp(pid: pid_t) -> (any RunningApp)? {
        state.withLockUnchecked { $0.apps[pid] != nil } ? FakeRunningApp(self, pid: pid) : nil
    }

    var frontmostApp: (any RunningApp)? {
        state.withLockUnchecked { $0.frontmostPid }.map { FakeRunningApp(self, pid: $0) }
    }

    func observeWorkspace(_ handler: @escaping @Sendable (WorkspaceEvent) -> Void) -> any WorkspaceObservation {
        let id = UUID()
        state.withLockUnchecked { $0.workspaceObservers[id] = handler }
        return FakeWorkspaceObservation { [weak self] in self?.state.withLockUnchecked { _ = $0.workspaceObservers.removeValue(forKey: id) } }
    }

    fileprivate func app(_ pid: pid_t) -> App? { state.withLockUnchecked { $0.apps[pid] } }

    // MARK: WindowSystem: time and display frames

    var now: TimeInterval { state.withLockUnchecked { $0.now } }

    @MainActor func startFrameTicker(_ onFrame: @escaping @MainActor () -> Void) -> any FrameTicker {
        let ticker = FakeFrameTicker(onFrame) { [weak self] ticker in
            self?.state.withLockUnchecked { _ = $0.tickers.removeValue(forKey: ObjectIdentifier(ticker)) }
        }
        state.withLockUnchecked { $0.tickers[ObjectIdentifier(ticker)] = ticker }
        return ticker
    }

    // MARK: WindowSystem: screens and input

    var screensHaveSeparateSpaces: Bool { state.withLockUnchecked { $0.screensHaveSeparateSpaces } }
    var isScreenLocked: Bool { state.withLockUnchecked { $0.isScreenLocked } }
    var isLeftMouseButtonDown: Bool { state.withLockUnchecked { $0.isLeftMouseButtonDown } }
    var mouseLocation: CGPoint { state.withLockUnchecked { $0.mouseLocation } }
}

/// A frame ticker of the fake: runs on `advance(by:)`, once per frame.
@MainActor
final class FakeFrameTicker: FrameTicker {
    fileprivate let onFrame: @MainActor () -> Void
    private let onStop: (FakeFrameTicker) -> Void
    init(_ onFrame: @escaping @MainActor () -> Void, onStop: @escaping (FakeFrameTicker) -> Void) {
        self.onFrame = onFrame
        self.onStop = onStop
    }
    func stop() { onStop(self) }
}

/// An app of the fake, read live from its table, as `NSRunningApplication` is.
private final class FakeRunningApp: RunningApp, @unchecked Sendable {
    private let fake: FakeWindowSystem
    let pid: pid_t
    init(_ fake: FakeWindowSystem, pid: pid_t) {
        self.fake = fake
        self.pid = pid
    }

    private var app: FakeWindowSystem.App? { fake.app(pid) }
    var bundleId: String? { app?.bundleId }
    var localizedName: String? { app?.name }
    var bundleURL: URL? { nil }
    var executableURL: URL? { nil }
    var launchDate: Date? { app?.launchDate }
    var activationPolicy: NSApplication.ActivationPolicy { app?.activationPolicy ?? .prohibited }
    var isHidden: Bool { app?.isHidden == true }
    var isTerminated: Bool { app?.isRunning != true }
    func activate() -> Bool {
        fake.activateApp(pid)
        return !isTerminated
    }
    func unhide() { fake.hideApp(pid, false) }
    func terminate() -> Bool {
        fake.quitApp(pid)
        return true
    }
}

private final class FakeWorkspaceObservation: WorkspaceObservation, @unchecked Sendable {
    private let onStop: () -> Void
    init(_ onStop: @escaping () -> Void) { self.onStop = onStop }
    func stop() { onStop() }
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
        var size = CGSize(
            width: min(max(requested.width, window.minSize.width), window.maxSize.width),
            height: min(max(requested.height, window.minSize.height), window.maxSize.height),
        )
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
