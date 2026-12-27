import AppKit
import Common
import os
import PrivateApi
import QuartzCore

/// mur — the `WindowSystem` macOS provides: Accessibility, the window
/// server (`CGWindowListCopyWindowInfo`), the kernel's process table,
/// LaunchServices and AppKit. Stateless: every call asks again.
/// How long one Accessibility call waits for the app before it gives up
/// with `AxError.cannotComplete`. AX's default is about 6 seconds, and it
/// is per element: an element an app hands out doesn't inherit it.
let axMessagingTimeout: Float = 1

final class RealWindowSystem: WindowSystem {

    // MARK: Accessibility

    var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    func requestAccessibilityTrust() -> Bool {
        AXIsProcessTrustedWithOptions([axTrustedCheckOptionPrompt: true] as CFDictionary)
    }

    func axWindowIds(pid: pid_t) throws(AxError) -> [UInt32] {
        try axWindowElements(pid: pid).map(\.windowId)
    }

    func axWindow(pid: pid_t, windowId: UInt32) throws(AxError) -> AxWindowInfo? {
        guard let element = try axWindowElement(pid: pid, windowId: windowId) else { return nil }
        let frame: CGRect? = switch (element.get(Ax.topLeftCornerAttr), element.get(Ax.sizeAttr)) {
            case (let topLeft?, let size?): CGRect(origin: topLeft, size: size)
            default: nil
        }
        return AxWindowInfo(
            role: element.get(Ax.roleAttr),
            subrole: element.get(Ax.subroleAttr),
            title: element.get(Ax.titleAttr),
            frame: frame,
            isMinimized: element.get(Ax.minimizedAttr) == true,
            isFullscreen: element.get(Ax.isFullscreenAttr) == true,
        )
    }

    func setAxFrame(pid: pid_t, windowId: UInt32, topLeft: CGPoint?, size: CGSize?) throws(AxError) {
        guard let element = try axWindowElement(pid: pid, windowId: windowId) else { return }
        if let size { try write(element, Ax.sizeAttr, size) }
        guard let topLeft else { return }
        try write(element, Ax.topLeftCornerAttr, topLeft)
        if let size { try write(element, Ax.sizeAttr, size) }
    }

    func setAxFrameForAnimation(pid: pid_t, windowId: UInt32, frame: CGRect, sizeFirst: Bool) throws(AxError) {
        guard let element = try axWindowElement(pid: pid, windowId: windowId) else { return }
        if sizeFirst { try write(element, Ax.sizeAttr, frame.size) }
        try write(element, Ax.topLeftCornerAttr, frame.origin)
        if !sizeFirst { try write(element, Ax.sizeAttr, frame.size) }
    }

    func observeAx(pid: pid_t, on elements: Set<AxObservedElement>, _ handler: @escaping @Sendable (AxEvent) -> Void) -> (any AxObservation)? {
        RealAxObservation.start(pid: pid, elements, handler)
    }

    private func axWindowElements(pid: pid_t) throws(AxError) -> [WindowIdAndAxUiElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axMessagingTimeout)
        var raw: AnyObject?
        let error = unsafe AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        switch error {
            // Not `Ax.windowsAttr`: its unit-test branch reads test dumps, and the
            // real suite runs this in a test process.
            case .success:
                return ((raw as? [AXUIElement]) ?? []).compactMap { element in
                    element.containingWindowId().map { (windowId: $0, ax: element) }
                }
            case .noValue, .attributeUnsupported: return []
            case .cannotComplete: throw .cannotComplete
            default: throw .failed(error.rawValue)
        }
    }

    private func axWindowElement(pid: pid_t, windowId: UInt32) throws(AxError) -> AXUIElement? {
        guard let element = try axWindowElements(pid: pid).first(where: { $0.windowId == windowId })?.ax else { return nil }
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        return element
    }

    private func write<Attr: WritableAttr>(_ element: AXUIElement, _ attr: Attr, _ value: Attr.T) throws(AxError) {
        guard let value = attr.setter(value) else { return }
        let error = AXUIElementSetAttributeValue(element, attr.key as CFString, value)
        switch error {
            case .success: return
            case .cannotComplete: throw .cannotComplete
            default: throw .failed(error.rawValue)
        }
    }

    // MARK: Window server

    func windowServerWindows(_ scope: WindowServerScope) -> [WindowServerWindow]? {
        let list: CFArray? = switch scope {
            case .all: CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
            case .onScreen: CGWindowListCopyWindowInfo([.excludeDesktopElements, .optionOnScreenOnly], CGWindowID(0))
            case .window(let windowId): CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId)
        }
        guard let infos = list as? [[String: Any]] else { return nil }
        return infos.compactMap { info in
            guard let windowId = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return nil }
            return WindowServerWindow(
                windowId: windowId,
                ownerPid: (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                bounds: (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) },
                layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                alpha: (info[kCGWindowAlpha as String] as? NSNumber).map { CGFloat($0.doubleValue) },
                isOnScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
            )
        }
    }

    // MARK: Processes

    func parentPid(of pid: pid_t) -> pid_t? {
        var info = unsafe kinfo_proc()
        var size = unsafe MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard unsafe sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let ppid = unsafe info.kp_eproc.e_ppid
        return ppid > 0 ? ppid : nil
    }

    /// `KERN_PROCARGS2`: argc, the executable path, NUL padding, then argv.
    func processArguments(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard unsafe sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard unsafe sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = unsafe Int(buffer.withUnsafeBytes { unsafe $0.load(as: Int32.self) })
        let parts = buffer[MemoryLayout<Int32>.size ..< size].split(separator: 0, omittingEmptySubsequences: true)
        guard parts.count > argc else { return nil }
        return parts.dropFirst().prefix(argc).map { String(decoding: $0, as: UTF8.self) }
    }

    func isProcessRunning(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false
    }

    // MARK: Running applications

    var runningApps: [any RunningApp] { NSWorkspace.shared.runningApplications.map(RealRunningApp.init) }

    func runningApp(pid: pid_t) -> (any RunningApp)? {
        NSRunningApplication(processIdentifier: pid).map(RealRunningApp.init)
    }

    var frontmostApp: (any RunningApp)? { NSWorkspace.shared.frontmostApplication.map(RealRunningApp.init) }

    func observeWorkspace(_ handler: @escaping @Sendable (WorkspaceEvent) -> Void) -> any WorkspaceObservation {
        RealWorkspaceObservation(handler)
    }

    func launchHasParentApp(pid: pid_t) -> Bool? {
        guard let launchServices = unsafe launchServices, let asn = unsafe launchServices.create(nil, pid)?.takeRetainedValue() else { return nil }
        guard let info = unsafe launchServices.copy(kLSDefaultSessionID, asn, nil)?.takeRetainedValue() as? [String: Any] else { return nil }
        return info["LSParentASN"] != nil
    }

    // MARK: Time and display frames

    var now: TimeInterval { Date().timeIntervalSinceReferenceDate }

    @MainActor func startFrameTicker(_ onFrame: @escaping @MainActor () -> Void) -> any FrameTicker {
        DisplayFrameTicker(onFrame)
    }

    // MARK: Screens and input

    var screensHaveSeparateSpaces: Bool { NSScreen.screensHaveSeparateSpaces }
    var isScreenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }
    var isLeftMouseButtonDown: Bool { NSEvent.pressedMouseButtons == 1 }
    var mouseLocation: CGPoint { NSEvent.mouseLocation }
}

// _LSCopyApplicationInformation / _LSASNCreateWithPid: private, stable for
// years; what `lsappinfo` itself uses. Looked up at runtime so a macOS that
// drops them only loses the launch origin (`BackgroundLaunch`).
private typealias LSASNCreateWithPid = @convention(c) (CFAllocator?, pid_t) -> Unmanaged<CFTypeRef>?
private typealias LSCopyApplicationInformation = @convention(c) (Int32, CFTypeRef?, CFArray?) -> Unmanaged<CFDictionary>?
private let kLSDefaultSessionID: Int32 = -2

private let launchServices: (create: LSASNCreateWithPid, copy: LSCopyApplicationInformation)? = {
    guard let handle = unsafe dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY),
          let create = unsafe dlsym(handle, "_LSASNCreateWithPid"),
          let copy = unsafe dlsym(handle, "_LSCopyApplicationInformation")
    else { return nil }
    return unsafe (unsafeBitCast(create, to: LSASNCreateWithPid.self), unsafeBitCast(copy, to: LSCopyApplicationInformation.self))
}()

/// One app's window notifications, on a thread of its own: an `AXObserver`
/// on the app element (window created, destroyed), on each window it has
/// now (moved, resized, destroyed, minimized and back), or both.
private final class RealAxObservation: AxObservation, @unchecked Sendable {
    private let handler: @Sendable (AxEvent) -> Void
    private let isStopped = OSAllocatedUnfairLock(initialState: false)

    private init(_ handler: @escaping @Sendable (AxEvent) -> Void) { self.handler = handler }

    static func start(pid: pid_t, _ elements: Set<AxObservedElement>, _ handler: @escaping @Sendable (AxEvent) -> Void) -> RealAxObservation? {
        let observation = RealAxObservation(handler)
        let started = DispatchSemaphore(value: 0)
        let isObserving = OSAllocatedUnfairLock(initialState: false)
        let thread = Thread {
            var observer: AXObserver? = nil
            let callback: AXObserverCallback = { _, element, notification, refcon in
                guard let refcon = unsafe refcon else { return }
                let observation = unsafe Unmanaged<RealAxObservation>.fromOpaque(refcon).takeUnretainedValue()
                guard let kind = AxNotification(rawValue: notification as String) else { return }
                observation.handler(AxEvent(notification: kind, windowId: element.containingWindowId()))
            }
            guard unsafe AXObserverCreate(pid, callback, &observer) == .success, let observer else {
                started.signal()
                return
            }
            let refcon = unsafe Unmanaged.passUnretained(observation).toOpaque()
            let app = AXUIElementCreateApplication(pid)
            for notification in [AxNotification.windowCreated, .destroyed] where elements.contains(.app) {
                unsafe _ = AXObserverAddNotification(observer, app, notification.rawValue as CFString, refcon)
            }
            var windows: AnyObject?
            if elements.contains(.windows), unsafe AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success {
                for window in (windows as? [AXUIElement]) ?? [] {
                    for notification in [AxNotification.moved, .resized, .destroyed, .miniaturized, .deminiaturized] {
                        unsafe _ = AXObserverAddNotification(observer, window, notification.rawValue as CFString, refcon)
                    }
                }
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
            isObserving.withLock { $0 = true }
            started.signal()
            while !observation.isStopped.withLock({ $0 }) {
                _ = CFRunLoopRunInMode(.defaultMode, 0.1, false)
            }
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
            withExtendedLifetime(observation) {}
        }
        thread.name = "mur AX observation \(pid)"
        thread.start()
        started.wait()
        return isObserving.withLock { $0 } ? observation : nil
    }

    func stop() {
        isStopped.withLock { $0 = true }
    }
}

/// Display-synced on macOS 14+ (`CADisplayLink` of the main screen, capped
/// at 60 Hz: every frame is an AX call into each animated app, and 120 Hz
/// only doubled the backlog of a slow one); a 60 Hz timer before that, or
/// with no screen.
@MainActor
private final class DisplayFrameTicker: NSObject, FrameTicker {
    private let onFrame: @MainActor () -> Void
    /// Type-erased to avoid an availability annotation on the stored property.
    private var displayLink: AnyObject?
    private var timer: Timer?

    init(_ onFrame: @escaping @MainActor () -> Void) {
        self.onFrame = onFrame
        super.init()
        if #available(macOS 14.0, *), let screen = NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(onDisplayFrame))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.onFrame() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    @objc private func onDisplayFrame() { onFrame() }

    func stop() {
        if #available(macOS 14.0, *) { (displayLink as? CADisplayLink)?.invalidate() }
        displayLink = nil
        timer?.invalidate()
        timer = nil
    }
}

/// An app as `NSRunningApplication` describes it.
final class RealRunningApp: RunningApp, @unchecked Sendable {
    private let app: NSRunningApplication
    init(_ app: NSRunningApplication) { self.app = app }

    var pid: pid_t { app.processIdentifier }
    var bundleId: String? { app.bundleIdentifier }
    var localizedName: String? { app.localizedName }
    var bundleURL: URL? { app.bundleURL }
    var executableURL: URL? { app.executableURL }
    var launchDate: Date? { app.launchDate }
    var activationPolicy: NSApplication.ActivationPolicy { app.activationPolicy }
    var isHidden: Bool { app.isHidden }
    var isTerminated: Bool { app.isTerminated }
    func activate() -> Bool { app.activate(options: .activateIgnoringOtherApps) }
    func unhide() { app.unhide() }
    func terminate() -> Bool { app.terminate() }
}

/// NSWorkspace's app notifications, on the main queue, as `WorkspaceEvent`s.
private final class RealWorkspaceObservation: WorkspaceObservation, @unchecked Sendable {
    private let tokens: [any NSObjectProtocol]

    init(_ handler: @escaping @Sendable (WorkspaceEvent) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        @Sendable func app(_ notification: Notification) -> (pid_t, String?) {
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            return (app?.processIdentifier ?? 0, app?.bundleIdentifier)
        }
        let kinds: [(Notification.Name, @Sendable (Notification) -> WorkspaceEvent)] = [
            (NSWorkspace.didLaunchApplicationNotification, { let (p, b) = app($0); return .launched(pid: p, bundleId: b) }),
            (NSWorkspace.didActivateApplicationNotification, { let (p, b) = app($0); return .activated(pid: p, bundleId: b) }),
            (NSWorkspace.didHideApplicationNotification, { let (p, b) = app($0); return .hidden(pid: p, bundleId: b) }),
            (NSWorkspace.didUnhideApplicationNotification, { let (p, b) = app($0); return .unhidden(pid: p, bundleId: b) }),
            (NSWorkspace.didTerminateApplicationNotification, { let (p, b) = app($0); return .terminated(pid: p, bundleId: b) }),
            (NSWorkspace.activeSpaceDidChangeNotification, { _ in .activeSpaceChanged }),
            (NSWorkspace.screensDidSleepNotification, { _ in .away(.displaysAsleep) }),
            (NSWorkspace.screensDidWakeNotification, { _ in .back(.displaysAsleep) }),
        ]
        tokens = kinds.map { name, event in
            center.addObserver(forName: name, object: nil, queue: .main) { handler(event($0)) }
        }
        // The lock screen and the screensaver say so only to the
        // distributed center.
        let distributed: [(String, WorkspaceEvent)] = [
            ("com.apple.screenIsLocked", .away(.screenLocked)),
            ("com.apple.screenIsUnlocked", .back(.screenLocked)),
            ("com.apple.screensaver.didstart", .away(.screensaver)),
            ("com.apple.screensaver.didstop", .back(.screensaver)),
        ]
        distributedTokens = distributed.map { name, event in
            DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { _ in handler(event) }
        }
    }

    private let distributedTokens: [any NSObjectProtocol]

    func stop() {
        for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        for token in distributedTokens { DistributedNotificationCenter.default().removeObserver(token) }
    }
}
