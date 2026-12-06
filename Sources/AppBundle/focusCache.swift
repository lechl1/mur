@MainActor private var lastKnownNativeFocusedWindowId: UInt32? = nil

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    // mur — an app started in the background (a depot relaunch) doesn't
    // take focus: stay put and give macOS's focus back (BackgroundLaunch).
    if let nativeFocused, nativeFocused.windowId != lastKnownNativeFocusedWindowId,
       declinesBackgroundLaunchFocus(nativeFocused) || declinesFocusAwaitingLaunch(nativeFocused)
    {
        focus.windowOrNil?.nativeFocus()
        return
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        _ = nativeFocused?.focusWindow()
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    nativeFocused?.macAppUnsafe.lastNativeFocusedWindowId = nativeFocused?.windowId
}

/// mur — while `mur launch` waits for an app's new window, that app
/// activating hands focus to one of its OTHER windows (a browser's last
/// window, on another workspace): stay put, the new window takes focus
/// when it opens (`PendingLaunches`).
@MainActor func declinesFocusAwaitingLaunch(_ window: Window) -> Bool {
    guard let appId = window.app.rawAppBundleId, focus.windowOrNil?.app.pid != window.app.pid else { return false }
    return pendingLaunches.awaits(appId: appId, now: .now)
}
