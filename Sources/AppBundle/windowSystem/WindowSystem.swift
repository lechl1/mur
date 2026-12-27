import AppKit
import os

/// mur — every question mur asks macOS, and every order it gives it, about
/// windows, apps, processes, screens and input: the seam between mur's
/// logic and the operating system.
///
/// One implementation is current (`windowSystem`): `RealWindowSystem`,
/// which calls Accessibility, the window server, the kernel and AppKit, in
/// the app; `FakeWindowSystem` (in the tests), which models them, quirks
/// included, in the fast suite. Logic never calls those APIs itself: a call
/// that bypasses this protocol is a call no test can reproduce. Adding an
/// operation means adding it here, to `RealWindowSystem` and to the fake
/// (see AGENTS.md, "Window system seam").
///
/// Not yet behind it (AGENTS.md lists them): the per-app Accessibility
/// threads of `MacApp`/`MacWindow`, which keep their elements and
/// subscriptions and are stood in for, one level up, by `TestApp` /
/// `TestWindow` (built on the fake); `NSScreen` (behind `Monitor`);
/// hotkeys, global input monitors and mouse posting.
protocol WindowSystem: AnyObject, Sendable {
    // MARK: Accessibility

    /// `AXIsProcessTrusted`: whether mur may use Accessibility at all.
    var isAccessibilityTrusted: Bool { get }
    /// `AXIsProcessTrustedWithOptions` with the prompt: asks the user once.
    func requestAccessibilityTrust() -> Bool
    /// The ids of the app's windows Accessibility lists (`AXWindows`), in its order.
    func axWindowIds(pid: pid_t) throws(AxError) -> [UInt32]
    /// One window as Accessibility describes it; `nil` when its element
    /// can't be found (closed, or an element the app destroyed).
    func axWindow(pid: pid_t, windowId: UInt32) throws(AxError) -> AxWindowInfo?
    /// Writes the frame the way mur does: size, then position, then the
    /// size again (the order matters to apps, see `MacApp.setFrame`). The
    /// app may answer with another size: its minimum, its own increments.
    func setAxFrame(pid: pid_t, windowId: UInt32, topLeft: CGPoint?, size: CGSize?) throws(AxError)
    /// One in-between frame of an animation (`WindowAnimator`): ONE size
    /// and ONE position write, the size first or last (`sizeFirst`). The
    /// app answers the size as it answers any (its minimum, its steps).
    /// `frame` is in Accessibility's coordinates (top-left origin).
    func setAxFrameForAnimation(pid: pid_t, windowId: UInt32, frame: CGRect, sizeFirst: Bool) throws(AxError)
    /// Delivers the app's window notifications (`AxEvent`) to `handler`, on
    /// a thread of the implementation's choosing, until `stop()`. Subscribed
    /// on the app's element (windows created and destroyed), on each window
    /// it has now (moved, resized, destroyed, minimized and back), or both.
    /// `nil` when the app can't be observed.
    func observeAx(pid: pid_t, on elements: Set<AxObservedElement>, _ handler: @escaping @Sendable (AxEvent) -> Void) -> (any AxObservation)?

    // MARK: Window server

    /// `CGWindowListCopyWindowInfo`. `nil` when the window server can't be asked.
    func windowServerWindows(_ scope: WindowServerScope) -> [WindowServerWindow]?

    // MARK: Processes

    /// The parent of `pid` in the kernel's process table.
    func parentPid(of pid: pid_t) -> pid_t?
    /// A process's argv, or `nil` when it can't be read.
    func processArguments(_ pid: pid_t) -> [String]?
    func isProcessRunning(_ pid: pid_t) -> Bool
    /// Whether LaunchServices recorded an app that asked for this launch
    /// (Dock, Finder, Spotlight…); `nil` when it can't be asked.
    func launchHasParentApp(pid: pid_t) -> Bool?

    // MARK: Running applications

    /// Every app running (`NSWorkspace.runningApplications`), in launch order.
    var runningApps: [any RunningApp] { get }
    /// The app of `pid` (`NSRunningApplication(processIdentifier:)`);
    /// `nil` for a process that is no app, or gone.
    func runningApp(pid: pid_t) -> (any RunningApp)?
    /// The app with the menu bar (`NSWorkspace.frontmostApplication`).
    var frontmostApp: (any RunningApp)? { get }
    /// Delivers what happens to apps (`WorkspaceEvent`, NSWorkspace's
    /// notifications) to `handler`, a moment after it happens, until the
    /// observation is stopped.
    func observeWorkspace(_ handler: @escaping @Sendable (WorkspaceEvent) -> Void) -> any WorkspaceObservation

    // MARK: Time and display frames

    /// Seconds, on the clock animations run by: real time on macOS, a
    /// clock the test advances in the fake.
    var now: TimeInterval { get }
    /// Calls `onFrame` on the main actor once per display frame (at most
    /// 60 Hz), until the ticker is stopped.
    @MainActor func startFrameTicker(_ onFrame: @escaping @MainActor () -> Void) -> any FrameTicker

    // MARK: Screens and input

    /// "Displays have separate Spaces".
    var screensHaveSeparateSpaces: Bool { get }
    /// The lock screen is up.
    var isScreenLocked: Bool { get }
    var isLeftMouseButtonDown: Bool { get }
    /// In AppKit's coordinates: from the bottom-left of the main screen.
    var mouseLocation: CGPoint { get }
}

/// mur — an app as macOS runs it (`NSRunningApplication`). Live: every
/// property is asked again when read.
protocol RunningApp: AnyObject, Sendable {
    var pid: pid_t { get }
    var bundleId: String? { get }
    var localizedName: String? { get }
    var bundleURL: URL? { get }
    var executableURL: URL? { get }
    var launchDate: Date? { get }
    var activationPolicy: NSApplication.ActivationPolicy { get }
    var isHidden: Bool { get }
    var isTerminated: Bool { get }
    /// Brings it to the front, before other apps (`activateIgnoringOtherApps`).
    @discardableResult func activate() -> Bool
    func unhide()
    /// Asks it to quit, as ⌘Q would.
    @discardableResult func terminate() -> Bool
}

extension RunningApp {
    var idForDebug: String {
        "PID: \(pid) ID: \(bundleId ?? executableURL?.description ?? "")"
    }
}

/// What happened to an app (NSWorkspace's notifications), with the app's
/// pid and bundle id as they were when it happened.
enum WorkspaceEvent: Sendable, Equatable {
    case launched(pid: pid_t, bundleId: String?)
    case activated(pid: pid_t, bundleId: String?)
    case hidden(pid: pid_t, bundleId: String?)
    case unhidden(pid: pid_t, bundleId: String?)
    case terminated(pid: pid_t, bundleId: String?)
    /// The active Space changed (`activeSpaceDidChangeNotification`).
    case activeSpaceChanged
    /// The user went away (the screen locked, the screensaver started, the
    /// displays slept) or came back.
    case away(AwayReason)
    case back(AwayReason)

    /// NSWorkspace's name for it: what the refresh it starts is logged as.
    var notificationName: String {
        switch self {
            case .launched: NSWorkspace.didLaunchApplicationNotification.rawValue
            case .activated: NSWorkspace.didActivateApplicationNotification.rawValue
            case .hidden: NSWorkspace.didHideApplicationNotification.rawValue
            case .unhidden: NSWorkspace.didUnhideApplicationNotification.rawValue
            case .terminated: NSWorkspace.didTerminateApplicationNotification.rawValue
            case .activeSpaceChanged: NSWorkspace.activeSpaceDidChangeNotification.rawValue
            case .away(let reason): "away: \(reason)"
            case .back(let reason): "back: \(reason)"
        }
    }

    var bundleId: String? {
        switch self {
            case .launched(_, let id), .activated(_, let id), .hidden(_, let id), .unhidden(_, let id), .terminated(_, let id): id
            case .activeSpaceChanged, .away, .back: nil
        }
    }
}

/// A running `observeWorkspace`.
protocol WorkspaceObservation: AnyObject, Sendable {
    func stop()
}

/// An Accessibility call that didn't get an answer.
enum AxError: Error, Equatable {
    /// The app didn't answer in time (`kAXErrorCannotComplete`): it can hang
    /// while still running and listed.
    case cannotComplete
    /// Any other AX error, by its raw value.
    case failed(Int32)
}

/// What Accessibility says about one window.
struct AxWindowInfo: Sendable, Equatable {
    let role: String?
    let subrole: String?
    let title: String?
    /// Origin at the top-left, as Accessibility gives it.
    let frame: CGRect?
    let isMinimized: Bool
    let isFullscreen: Bool
}

/// The window notifications mur subscribes to.
enum AxNotification: String, Sendable {
    case moved = "AXMoved"
    case resized = "AXResized"
    case windowCreated = "AXWindowCreated"
    case destroyed = "AXUIElementDestroyed"
    case miniaturized = "AXWindowMiniaturized"
    case deminiaturized = "AXWindowDeminiaturized"
}

struct AxEvent: Sendable, Equatable {
    let notification: AxNotification
    /// `nil` when the element can't name its window any more: a destroyed
    /// window's element answers no questions.
    let windowId: UInt32?
}

enum AxObservedElement: Sendable, Hashable {
    case app
    case windows
}

protocol AxObservation: AnyObject, Sendable {
    func stop()
}

/// A running `startFrameTicker`.
@MainActor
protocol FrameTicker: AnyObject {
    func stop()
}

/// Which windows `windowServerWindows` lists.
enum WindowServerScope: Sendable, Equatable {
    /// Every window, on screen or not (`.optionAll`).
    case all
    /// On screen, without the desktop (`.optionOnScreenOnly`, `.excludeDesktopElements`).
    case onScreen
    /// Just this one (`.optionIncludingWindow`).
    case window(UInt32)
}

/// One window as the window server lists it. A field the window server
/// left out is `nil`.
struct WindowServerWindow: Sendable, Equatable {
    let windowId: UInt32
    let ownerPid: pid_t?
    let bounds: CGRect?
    let layer: Int?
    let alpha: CGFloat?
    let isOnScreen: Bool
}

private let installedWindowSystem = OSAllocatedUnfairLock<any WindowSystem>(initialState: RealWindowSystem())

/// The current window system: the real one, unless a test installed the fake.
var windowSystem: any WindowSystem { installedWindowSystem.withLock { $0 } }

func installWindowSystem(_ system: any WindowSystem) {
    installedWindowSystem.withLock { $0 = system }
}
