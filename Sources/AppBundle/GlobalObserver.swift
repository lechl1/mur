import AppKit
import Common

enum GlobalObserver {
    private static func onNotif(_ notification: Notification) {
        // Third line of defence against lock screen window. See: closedWindowsCache
        // Second and third lines of defence are technically needed only to avoid potential flickering
        if (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == lockScreenAppBundleId {
            return
        }
        let notifName = notification.name.rawValue
        Task { @MainActor in
            if !TrayMenuModel.shared.isEnabled { return }
            if notifName == NSWorkspace.didActivateApplicationNotification.rawValue {
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName), optimisticallyPreLayoutWorkspaces: true)
            } else {
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName))
            }
        }
    }

    private static func onHideApp(_ notification: Notification) {
        let notifName = notification.name.rawValue
        fireAndForget { @MainActor in
            guard let token: RunSessionGuard = .isServerEnabled else { return }
            try await runLightSession(.globalObserver(notifName), token) {
                if config.automaticallyUnhideMacosHiddenApps {
                    if let w = prevFocus?.windowOrNil,
                       w.macAppUnsafe.nsApp.isHidden,
                       // "Hide others" (cmd-alt-h) -> don't force focus
                       // "Hide app" (cmd-h) -> force focus
                       MacApp.allAppsMap.values.count(where: { $0.nsApp.isHidden }) == 1
                    {
                        // Force focus
                        _ = w.focusWindow()
                        w.nativeFocus()
                    }
                    for app in MacApp.allAppsMap.values {
                        app.nsApp.unhide()
                    }
                }
            }
        }
    }

    /// mur — the opaque observers handed back by the block-based
    /// `addObserver`. They must be kept: NotificationCenter is the only
    /// other holder, and a dropped token is a registration that can never
    /// be removed. mur's observers live as long as the process, so this is
    /// simply where they live.
    @MainActor private static var observerTokens: [any NSObjectProtocol] = []

    @MainActor
    static func initObserver() {
        let nc = NSWorkspace.shared.notificationCenter
        observerTokens += [
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: onNotif),
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: onNotif),
            nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main, using: onHideApp),
            nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main, using: onNotif),
            nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: onNotif),
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main, using: onNotif),
        ]

        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { _ in
            // todo reduce number of refreshSession in the callback
            //  resetManipulatedWithMouseIfPossible might call its own refreshSession
            //  The end of the callback calls refreshSession
            fireAndForget { @MainActor in
                lastUserClickDate = .now // mur — see BackgroundLaunch
                guard let token: RunSessionGuard = .isServerEnabled else { return }
                // mur — drag-drop snap. Commit a grid drag (if any)
                // before resetting the mouse-manipulation state.
                if let session = gridDragSession {
                    gridDragSession = nil
                    // mur — the window glides from where it was dropped
                    // into its cell. The drag cleared its last rect, and
                    // without one it jumped there in one frame.
                    if let window = Window.get(byId: session.windowId), window.lastAppliedLayoutPhysicalRect == nil {
                        window.lastAppliedLayoutPhysicalRect = (try? await window.getAxRect()).flatMap { $0.isPlausibleWindowSize ? $0 : nil }
                    }
                    commitStackingDrop(session)
                    // mur — a mouse drag/resize just changed the layout;
                    // persist the new state (all windows, plus terminal
                    // sessions) the same way a keyboard move does — even
                    // in the minute restore mode lasts.
                    endRestoreMode()
                    persistWindowStateSoon()
                }
                // mur — `try?`, not `try`: this used to be able to throw
                // past everything below it, including the refresh that
                // snaps a just-dragged window back into its cell.
                try? await resetManipulatedWithMouseIfPossible()
                let mouseLocation = mouseLocation
                let clickedMonitor = mouseLocation.monitorApproximation
                switch true {
                    // Detect clicks on desktop of different monitors
                    case clickedMonitor.activeWorkspace != focus.workspace:
                        _ = try await runLightSession(.globalObserverLeftMouseUp, token) {
                            clickedMonitor.activeWorkspace.focusWorkspace()
                        }
                    // Detect close button clicks for unfocused windows. Yes, kAXUIElementDestroyedNotification is that unreliable
                    //  And trigger new window detection that could be delayed due to mouseDown event
                    default:
                        scheduleCancellableCompleteRefreshSession(.globalObserverLeftMouseUp)
                }
            }
        }

        // Only `.mouseMoved`: a drag delivers `.leftMouseDragged` instead, and
        // the mouse-up handler above focuses where the drag ended.
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in
            Task { @MainActor in onGlobalMouseMoved() }
        }
    }
}
