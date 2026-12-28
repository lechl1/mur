import AppKit
import Common

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since macOS 14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let runningApp: any RunningApp
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private var windowsCount = 0
    var lastNativeFocusedWindowId: UInt32? = nil
    private var thread: Thread?
    private var setFrameJobs: [UInt32: RunLoopJob] = [:]
    @MainActor private static var focusJob: RunLoopJob? = nil

    /*conforms*/ var name: String? { runningApp.localizedName }
    /*conforms*/ var execPath: String? { runningApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { runningApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    private init(_ runningApp: any RunningApp, _ axApp: AXUIElement, _ axSubscriptions: [AxSubscription], _ thread: Thread) {
        self.runningApp = runningApp
        self.axApp = .init(axApp)
        self.pid = runningApp.pid
        self.rawAppBundleId = runningApp.bundleId
        self.appId = runningApp.bundleId.flatMap { KnownBundleId.init(rawValue: $0) }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor
    @discardableResult
    static func getOrRegister(_ runningApp: any RunningApp) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if runningApp.bundleId == lockScreenAppBundleId { return nil }
        let pid = runningApp.pid
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        // mur — bound `wip.await()` so a wedged AX-subscription thread
        // (some apps refuse to respond to AXObserverAddNotification for
        // 10+ seconds) doesn't deadlock the entire daemon. If the wait
        // times out we return nil; the background thread keeps running
        // and may populate `allAppsMap[pid]` later, in which case the
        // next getOrRegister call returns the cached entry immediately.
        let wipTimeoutNs: UInt64 = 1_500_000_000 // 1.5s

        // mur — one attempt per call. A registration that finished without an
        // app (no AX subscription took: the process died, or refuses AX)
        // stores nothing in `allAppsMap`, so looping back to the top started
        // the next attempt at once: a Brave process that had quit while still
        // listed spawned an AX thread after another for a day, 115% CPU and
        // ~1500 threads alive at a time. `withAxDeadline` doesn't cancel the
        // operation it stops waiting for, so nothing ever ended that loop.
        // The next refresh tries again.
        if let existing = allAppsMap[pid] { return existing }
        try checkCancellation()
        if let wip = wipPids[pid] {
            let signaled = await Self.awaitOrTimeout(wip, nanoseconds: wipTimeoutNs)
            return signaled ? allAppsMap[pid] : nil
        }
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: runningApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(runningApp.pid)
                // mur — every read on this thread waited AX's default
                // ~6s for a hung app, and the refresh waited with it.
                AXUIElementSetMessagingTimeout(axApp, axMessagingTimeout)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification]),
                ]
                let job = RunLoopJob()
                let subscriptions = (try? unsafe AxSubscription.bulkSubscribe(runningApp, axApp, job, handlers)) ?? []
                let isGood = !subscriptions.isEmpty
                let app = isGood ? MacApp(runningApp, axApp, subscriptions, Thread.current) : nil
                Task { @MainActor in
                    allAppsMap[pid] = app
                    await wip.signalToAll()
                    wipPids[pid] = nil
                }
                if isGood {
                    CFRunLoopRun()
                }
            }
        }
        thread.name = "AxAppThread \(runningApp.idForDebug)"
        thread.start()
        let signaled = await Self.awaitOrTimeout(wip, nanoseconds: wipTimeoutNs)
        return signaled ? allAppsMap[pid] : nil
    }

    /// Race `wip.await()` against a sleep. Returns `true` if the latch
    /// signaled before the deadline, `false` on timeout (or cancel).
    /// Used by `getOrRegister` so a wedged AX-subscription thread never
    /// deadlocks the main actor.
    private static func awaitOrTimeout(
        _ wip: AwaitableOneTimeBroadcastLatch,
        nanoseconds: UInt64,
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await wip.await()
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: nanoseconds)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    func closeAndUnregisterAxWindow(_ windowId: UInt32) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        _ = withWindowAsync(windowId) { [windows] window, job in
            guard let closeButton = window.get(Ax.closeButtonAttr) else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: windowId)
            }
        }
    }

    func getAxSize(_ windowId: UInt32) async throws -> CGSize? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.sizeAttr)
        }
    }

    // todo merge together with detectNewWindows
    func getFocusedWindow() async throws -> Window? {
        let windowId = try await thread?.runInLoop { [runningApp, axApp, windows] job in
            try axApp.threadGuarded.get(Ax.focusedWindowAttr)
                .flatMap { try windows.threadGuarded.getOrRegisterAxWindow(windowId: $0.windowId, $0.ax.cast, runningApp, job) }?
                .windowId
        }
        guard let windowId else { return nil }
        return try await MacWindow.getOrRegister(windowId: windowId, macApp: self)
    }

    @MainActor func nativeFocus(_ windowId: UInt32) {
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!windowSystem.screensHaveSeparateSpaces || monitors.count == 1) &&
            (lastNativeFocusedWindowId == windowId || windowsCount == 1)
        {
            runningApp.activate()
        } else {
            MacApp.focusJob = withWindowAsync(windowId) { [runningApp] window, job in
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                window.set(Ax.isMainAttr, true)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                runningApp.activate()
            }
        }
    }

    func setAxFrame(_ windowId: UInt32, _ topLeft: CGPoint?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId) { [axApp] window, job in
            try disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window, topLeft, size, job)
            }
        }
    }

    /// One in-between animation frame: see `Window.setAxFrameForAnimation`.
    /// `landed` runs on the app's AX thread once the frame is written (or
    /// given up on).
    func setAxFrameForAnimation(_ windowId: UInt32, _ rect: Rect, sizeFirst: Bool, landed: @escaping @Sendable () -> Void) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId) { [axApp] window, job in
            defer { landed() }
            try disableAnimations(app: axApp.threadGuarded, job) {
                if sizeFirst { window.set(Ax.sizeAttr, rect.size) }
                try job.checkCancellation()
                window.set(Ax.topLeftCornerAttr, rect.topLeftCorner)
                if !sizeFirst {
                    try job.checkCancellation()
                    window.set(Ax.sizeAttr, rect.size)
                }
            }
        }
    }

    func setAxFrameBlocking(_ windowId: UInt32, _ topLeft: CGPoint?, _ size: CGSize?) async throws {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        try await withWindow(windowId) { [axApp] window, job in
            try disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window, topLeft, size, job)
            }
        }
    }

    func getAxWindowsCount() async throws -> Int? {
        try await thread?.runInLoop { [axApp] job in
            axApp.threadGuarded.get(Ax.windowsAttr)?.count
        }
    }

    func getAxRect(_ windowId: UInt32) async throws -> Rect? {
        try await withWindow(windowId) { window, job in
            guard let topLeftCorner = window.get(Ax.topLeftCornerAttr) else { return nil }
            guard let size = window.get(Ax.sizeAttr) else { return nil }
            return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
        }
    }

    func isWindowHeuristic(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?) async throws -> Bool {
        return try await withWindow(windowId) { [runningApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, runningApp.activationPolicy, windowLevel)
        } == true
    }

    /// mur — a window whose Accessibility element can't be found is a popup,
    /// not a window. Brave destroys its link-hover bubble's element on every
    /// hide and makes a new one on the next show, under the same window id:
    /// asked in between, the element was gone, the type fell back to
    /// `.window`, the window server hadn't listed the bubble yet either (so
    /// the size check let it through) and it got a tile, several times a
    /// second. A real window caught that way isn't lost: every refresh
    /// tiles a popup that turns out to be a window (`validateStillPopups`).
    func getAxUiElementWindowType(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?) async throws -> AxUiElementWindowType {
        return try await withWindow(windowId) { [runningApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, runningApp.activationPolicy, windowLevel)
        } ?? .popup
    }

    /// mur — see `floatsFromStartReason`.
    func floatsFromStartReason(_ windowId: UInt32) async throws -> String? {
        try await withWindow(windowId) { [appId, pid] window, job in
            if let reason = window.floatsFromStartReason(appId) { return reason }
            guard window.mayBeOfOneSize() else { return nil }
            return SizeProbe.refusesEverySize(windowSystem, pid: pid, windowId: windowId) == true
                ? "a window that takes no other size" : nil
        } ?? nil
    }

    func isDialogHeuristic(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?) async throws -> Bool {
        try await withWindow(windowId) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } == true
    }

    func setNativeFullscreen(_ windowId: UInt32, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: UInt32, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: UInt32) async throws -> [String: Json] {
        try await withWindow(windowId) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo() async throws -> [String: Json] {
        try await thread?.runInLoop { [axApp] job in
            dumpAxRecursive(axApp.threadGuarded, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: UInt32) async throws -> String? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.titleAttr)
        }
    }

    /// The window's cwd, read from its represented document URL
    /// (`file://…` → path). Terminals with shell integration set this to
    /// the current working directory. `nil` if unset / not a `file://` URL.
    func getAxCwd(_ windowId: UInt32) async throws -> String? {
        let doc = try await withWindow(windowId) { window, job in
            window.get(Ax.documentAttr)
        }
        guard let doc, let url = URL(string: doc), url.isFileURL else { return nil }
        return url.path
    }

    func isMacosNativeFullscreen(_ windowId: UInt32) async throws -> Bool? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.isFullscreenAttr)
        }
    }

    func isMacosNativeMinimized(_ windowId: UInt32) async throws -> Bool? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.minimizedAttr)
        }
    }

    @MainActor
    static func refreshAllAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [MacApp: [UInt32]] {
        for (_, app) in MacApp.allAppsMap { // gc dead apps
            try checkCancellation()
            if app.runningApp.isTerminated {
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(of: (pid_t, [UInt32]).self, returning: [MacApp: [UInt32]].self) { group in
            func refreshTheApp(_ runningApp: any RunningApp) {
                group.addTask { @Sendable @MainActor in
                    try await refreshOneApp(runningApp, frontmostAppBundleId: frontmostAppBundleId)
                }
            }
            // Register new apps
            for runningApp in windowSystem.runningApps {
                try checkCancellation()
                if runningApp.activationPolicy == .regular {
                    refreshTheApp(runningApp)
                }
            }
            for (_, app) in MacApp.allAppsMap {
                try checkCancellation()
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                if app.runningApp.activationPolicy != .regular {
                    refreshTheApp(app.runningApp)
                }
            }
            var result: [MacApp: [UInt32]] = [:]
            for try await (pid, windowIds) in group {
                if let app = MacApp.allAppsMap[pid] {
                    result[app] = windowIds
                }
            }
            return result
        }
    }

    /// mur — alive window ids of ONE app, bounded like a full refresh. Lets a
    /// window-destroyed notification prune and re-layout without waiting on
    /// every other app's AX query.
    @MainActor
    static func refreshAliveWindowIds(ofPid pid: pid_t) async throws -> (MacApp, [UInt32])? {
        guard let runningApp = windowSystem.runningApp(pid: pid), runningApp.activationPolicy == .regular else { return nil }
        let (_, ids) = try await refreshOneApp(runningApp, frontmostAppBundleId: windowSystem.frontmostApp?.bundleId)
        guard let app = MacApp.allAppsMap[pid] else { return nil }
        return (app, ids)
    }

    /// The app's alive window ids, or `nil` when the app couldn't be asked
    /// (an AX error). Throws `AxDeadlineError` when it didn't answer in
    /// time. Either way the caller reports the windows mur already knows:
    /// see `refreshOneApp`.
    fileprivate func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [UInt32]? {
        if runningApp.isTerminated {
            await destroy()
            return []
        }
        guard let thread else { return [] }
        // mur — bound this AX-thread hop with a deadline so a slow
        // app's AX thread can't hang the heavy-refresh TaskGroup. The
        // task group waits for ALL apps to report; one wedged app
        // would block window registration for every other app, leaving
        // the daemon up but the grid empty.
        //
        // A timeout or an AX error must NOT read as "no windows": the
        // caller garbage-collects every window missing from the answer,
        // so an app that blocked 1.6s (Brave, an indexing IntelliJ) lost
        // every window — columns collapsed, windows on other workspaces
        // were recorded as closed elsewhere, then re-registered as new.
        // So a timeout throws `AxDeadlineError` and an error returns nil,
        // and `refreshOneApp` reports the known windows for both. The Task
        // running on the AX thread continues to completion in the
        // background.
        let timeoutNs: UInt64 = 1_500_000_000
        let runLoopJob = RunLoopJob()
        let guardBox = ResumeOnceGuard()
        let result: AppWindowsAnswer = await withCheckedContinuation { (cont: CheckedContinuation<AppWindowsAnswer, Never>) in
            thread.runInLoopAsync(job: runLoopJob, autoCheckCancelled: false) { [runningApp, windows, axApp] (job) in
                if job.isCancelled {
                    if guardBox.tryClaim() { cont.resume(returning: .timedOut) }
                    return
                }
                do {
                    var alive: [UInt32: AxWindow] = windows.threadGuarded
                    var dead = [UInt32: AxWindow]()
                    if frontmostAppBundleId != lockScreenAppBundleId {
                        (alive, dead) = try alive.partition {
                            try job.checkCancellation()
                            return $0.value.ax.containingWindowId() != nil
                        }
                    }
                    for (id, window) in axApp.threadGuarded.get(Ax.windowsAttr) ?? [] {
                        try job.checkCancellation()
                        try alive.getOrRegisterAxWindow(windowId: id, window, runningApp, job)
                    }
                    windows.threadGuarded = alive
                    if guardBox.tryClaim() {
                        cont.resume(returning: .answered(alive: Array(alive.keys), dead: Array(dead.keys)))
                    }
                } catch {
                    // The timer cancels the job: a cancellation here is the timeout.
                    if guardBox.tryClaim() { cont.resume(returning: job.isCancelled ? .timedOut : .failed) }
                }
            }
            let delaySec = Double(timeoutNs) / 1_000_000_000
            DispatchQueue.global().asyncAfter(deadline: .now() + delaySec) {
                if guardBox.tryClaim() {
                    runLoopJob.cancel()
                    cont.resume(returning: .timedOut)
                }
            }
        }
        switch result {
            case .timedOut: throw AxDeadlineError()
            case .failed: return nil
            case .answered(let alive, let dead):
                windowsCount = alive.count
                for windowId in dead {
                    setFrameJobs.removeValue(forKey: windowId)?.cancel()
                }
                return alive
        }
    }

    private func destroy() async {
        // mur — its windows go back to their workspaces if it reopens soon.
        _ = await Task { @MainActor [pid, rawAppBundleId] in
            _ = MacApp.allAppsMap.removeValue(forKey: pid)
            forgetLaunchOrigin(pid: pid)
            backgroundLaunchWindows.forget(pid: pid)
            // An app that missed the refresh deadline and quit before it
            // answered again left its entry for good.
            unresponsiveApps.removeValue(forKey: pid)
            if let rawAppBundleId {
                relaunchedApps.noteTerminated(rawAppBundleId)
                appInstanceCounts.noteTerminated(rawAppBundleId)
            }
        }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync { [windows, appAxSubscriptions, axApp] job in
            appAxSubscriptions.destroy() // Destroy AX objects in reverse order of their creation
            windows.destroy()
            axApp.destroy()
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(_ windowId: UInt32, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?) async throws -> T? {
        try await thread?.runInLoop { [windows] job in
            guard let window = windows.threadGuarded[windowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: UInt32, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        thread?.runInLoopAsync { [windows] job in
            guard let window = windows.threadGuarded[windowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ runningApp: any RunningApp, _ job: RunLoopJob) throws -> AxWindow? {
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        AXUIElementSetMessagingTimeout(ax, axMessagingTimeout) // mur — not inherited from the app element
        let subscriptions = try unsafe AxSubscription.bulkSubscribe(runningApp, ax, job, handlers)
        return !subscriptions.isEmpty ? AxWindow(windowId: windowId, ax, subscriptions) : nil
    }
}

extension [UInt32: AxWindow] {
    @discardableResult
    fileprivate mutating func getOrRegisterAxWindow(windowId id: UInt32, _ axWindow: AXUIElement, _ runningApp: any RunningApp, _ job: RunLoopJob) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, runningApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func setFrame(_ window: AXUIElement, _ topLeft: CGPoint?, _ size: CGSize?, _ job: RunLoopJob) throws {
    // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
    //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
    if let size { window.set(Ax.sizeAttr, size) }
    try job.checkCancellation()
    if let topLeft { window.set(Ax.topLeftCornerAttr, topLeft) } else { return }
    try job.checkCancellation()
    if let size { window.set(Ax.sizeAttr, size) }
}

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
private func disableAnimations<T>(app: AXUIElement, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    let wasEnabled = app.get(Ax.enhancedUserInterfaceAttr) == true
    if wasEnabled {
        app.set(Ax.enhancedUserInterfaceAttr, false)
    }
    defer {
        if wasEnabled {
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }
    try job.checkCancellation()
    return try body()
}

/// mur — how long one app gets to answer the per-refresh AX query before
/// the refresh moves on without it (see `withAxDeadline`). Generous
/// enough for a browser mid-startup, short enough that a wedged app costs
/// one beat rather than every future refresh.
private let appRefreshDeadline: UInt64 = 2_000_000_000

/// How long an app that missed the deadline is skipped outright before
/// mur probes it again. Without this, one wedged app adds
/// `appRefreshDeadline` to EVERY refresh for as long as it stays wedged.
private let unresponsiveAppRetryAfter: TimeInterval = 10

/// Apps that missed `appRefreshDeadline`, and when. Cleared as soon as one
/// answers again.
@MainActor private var unresponsiveApps: [pid_t: Date] = [:]

/// Whether `pid` missed `appRefreshDeadline` lately: its windows aren't
/// asked about until `unresponsiveAppRetryAfter` has passed.
@MainActor func isUnresponsiveApp(_ pid: pid_t) -> Bool {
    unresponsiveApps[pid].map { -$0.timeIntervalSinceNow < unresponsiveAppRetryAfter } ?? false
}

/// What one app's window query came back with.
private enum AppWindowsAnswer: Sendable {
    case answered(alive: [UInt32], dead: [UInt32])
    case timedOut
    case failed
}

/// The windows mur has already registered for an app — what a refresh
/// reports for an app it decided not to wait for.
@MainActor private func knownWindowIds(ofPid pid: pid_t) -> [UInt32] {
    MacWindow.allWindows.filter { $0.macApp.runningApp.pid == pid }.map { $0.windowId }
}

/// mur — refresh ONE app's window list, bounded by a deadline.
///
/// An app can stop answering the Accessibility API while still running and
/// still listed in `runningApplications`. An unbounded `await` on such an
/// app never returns, and `refreshAllAndGetAliveWindowIds` waits for every
/// app, so one wedged app stops every refresh session in the process —
/// measured on a live session with a hung Preview, where not one
/// background refresh completed and the layout only ever updated when a
/// CLI command happened to run a light session instead.
///
/// The deadline covers registration as well as the query: a wedged app
/// hangs on the way IN, inside `getOrRegister`, as often as on the query.
@MainActor
private func refreshOneApp(
    _ runningApp: any RunningApp,
    frontmostAppBundleId: String?,
) async throws -> (pid_t, [UInt32]) {
    let pid = runningApp.pid
    // An app that just missed the deadline will very likely miss it again.
    // Paying `appRefreshDeadline` on every refresh would make every refresh
    // that slow, so skip it outright and re-probe later.
    if isUnresponsiveApp(pid) {
        return (pid, knownWindowIds(ofPid: pid))
    }
    do {
        let windowIds = try await withAxDeadline(nanoseconds: appRefreshDeadline) { () async throws -> [UInt32]? in
            guard let app = try await MacApp.getOrRegister(runningApp) else { return [] }
            return try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId)
        }
        unresponsiveApps[pid] = nil
        // An AX error answers nothing about the windows: keep the known ones.
        return (pid, windowIds ?? knownWindowIds(ofPid: pid))
    } catch is AxDeadlineError { // `appRefreshDeadline`, or the AX hop's own shorter one
        unresponsiveApps[pid] = .now
        // Report the windows mur already knows about, NOT an empty list: the
        // caller garbage-collects every window missing from the result, and a
        // silent app must not look like an app that closed all its windows.
        return (pid, knownWindowIds(ofPid: pid))
    }
}
