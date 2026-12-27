import AppKit
import Common

enum GlobalObserver {
    /// What NSWorkspace says happened to an app (`windowSystem.observeWorkspace`).
    @Sendable private static func onWorkspaceEvent(_ event: WorkspaceEvent) {
        // Third line of defence against lock screen window. See: closedWindowsCache
        // Second and third lines of defence are technically needed only to avoid potential flickering
        if event.bundleId == lockScreenAppBundleId { return }
        switch event {
            case .away(let reason):
                Task { @MainActor in awayTime.note(reason, away: true) }
                return
            case .back(let reason):
                Task { @MainActor in awayTime.note(reason, away: false) }
                return
            default: break
        }
        if case .hidden = event {
            onHideApp(event.notificationName)
            return
        }
        let notifName = event.notificationName
        Task { @MainActor in
            if !TrayMenuModel.shared.isEnabled { return }
            if case .activated = event {
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName), optimisticallyPreLayoutWorkspaces: true)
            } else {
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName))
            }
        }
    }

    private static func onHideApp(_ notifName: String) {
        fireAndForget { @MainActor in
            guard let token: RunSessionGuard = .isServerEnabled else { return }
            try await runLightSession(.globalObserver(notifName), token) {
                if config.automaticallyUnhideMacosHiddenApps {
                    if let w = prevFocus?.windowOrNil,
                       w.macAppUnsafe.runningApp.isHidden,
                       // "Hide others" (cmd-alt-h) -> don't force focus
                       // "Hide app" (cmd-h) -> force focus
                       MacApp.allAppsMap.values.count(where: { $0.runningApp.isHidden }) == 1
                    {
                        // Force focus
                        _ = w.focusWindow()
                        w.nativeFocus()
                    }
                    for app in MacApp.allAppsMap.values {
                        app.runningApp.unhide()
                    }
                }
            }
        }
    }

    /// mur — the observation must be kept: a dropped one stops. mur's lives
    /// as long as the process, so this is simply where it lives.
    @MainActor private static var workspaceObservation: (any WorkspaceObservation)?

    @MainActor
    static func initObserver() {
        workspaceObservation = windowSystem.observeWorkspace(onWorkspaceEvent)
        // Away already: no notification will say so.
        if windowSystem.isScreenLocked { awayTime.note(.screenLocked, away: true) }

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
