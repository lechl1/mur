import AppKit

enum AxUiElementWindowType: String {
    case window
    case dialog
    /// Not even a real window
    case popup

    static func new(isWindow: Bool, isDialog: () -> Bool) -> AxUiElementWindowType {
        switch true {
            case !isWindow: .popup
            case isDialog(): .dialog
            default: .window
        }
    }
}

// Covered by tests in ./axDumps in the repo root
extension AxUiElementMock {
    // 'isDialogHeuristic' function name is referenced in the guide
    func isDialogHeuristic(
        _ id: KnownBundleId?,
        _ windowLevel: MacOsWindowLevel?,
    ) -> Bool {
        // Note: a lot of windows don't have title on startup. So please don't rely on the title

        if id == ._1password && windowLevel != .normalWindow {
            return true
        }

        if id == .iphonesimulator {
            return true
        }

        // Don't tile:
        // - Chrome cmd+f window ("AXUnknown" value)
        // - login screen (Yes fuck, it's also a window from Apple's API perspective) ("AXUnknown" value)
        // - XCode "Build succeeded" popup
        // - IntelliJ tooltips, context menus, drop downs
        // - macOS native file picker (IntelliJ -> "Open...") (kAXDialogSubrole value)
        //
        // Minimized windows or windows of a hidden app have subrole "AXDialog"
        if get(Ax.subroleAttr) != kAXStandardWindowSubrole &&
            id != .qutebrowser // qutebrowser regular window has AXDialog subrole when decorations are disabled
        {
            return true
        }
        // Firefox: Picture in Picture window doesn't have minimize button.
        // todo. bug: when firefox shows non-native fullscreen, minimize button is disabled for all other non-fullscreen windows
        if id?.isFirefox == true && get(Ax.minimizeButtonAttr)?.get(Ax.enabledAttr) != true {
            return true
        }
        if id == .photoBooth { return true }
        if id == .ghostty {
            return get(Ax.fullscreenButtonAttr)?.get(Ax.enabledAttr) != true &&
                get(Ax.closeButtonAttr)?.get(Ax.enabledAttr) == true
        }
        // Heuristic: float windows without fullscreen button (such windows are not designed to be big)
        // - IntelliJ various dialogs (Rebase..., Edit commit message, Settings, Project structure)
        // - Finder copy file dialog
        // - System Settings
        // - Apple logo -> About this Mac
        // - Calculator
        // - Battle.net login dialog
        // Fullscreen button is presented but disabled:
        // - Safari -> Pinterest -> Log in with Google
        // - Kap screen recorder https://github.com/wulkano/Kap
        // - flameshot? https://github.com/nikitabobko/AeroSpace/issues/112
        // - Drata Agent https://github.com/nikitabobko/AeroSpace/issues/134
        if get(Ax.fullscreenButtonAttr)?.get(Ax.enabledAttr) != true &&
            id != .gimp && // Gimp doesn't show fullscreen button

            // "Drag out" a tab out of Chrome window. Technically, it shouldn't be necessary, but
            // apparently there is some sort of race condition between users releasing mouse up and
            // Chrome reactivating the fullscreen button
            // todo: consider checking for fullscreen cirteria periodically (downside: will affect performance)
            id != .chrome &&

            id != .activityMonitor && // Activity Monitor doesn't show fullscreen button

            // Terminal apps and Emacs have an option to hide their title bars
            id != .alacritty && // ~/.alacritty.toml: window.decorations = "Buttonless"
            id != .kitty && // ~/.config/kitty/kitty.conf: hide_window_decorations titlebar-and-corners
            id != .wezterm &&
            id != .qutebrowser && // :set window.hide_decoration
            id != .iterm2 &&
            id != .emacs &&
            id?.isVscode != true && // "window.nativeFullScreen": false
            id != .steam
        {
            return true
        }
        return false
    }

    /// mur — an AppKit alert (`NSAlert` run on its own, not as a sheet): a
    /// modal `AXDialog` whose description is "alert". Ghostty asks with one
    /// before quitting ("You have 10 windows with running processes…",
    /// recorded live) and after checking for updates
    /// (`axDumps/ghostty_check_for_updates_2_alert.json5`). Modal alone
    /// isn't enough: IntelliJ's native Open panel and Xcode's "installing
    /// components" window are modal dialogs too, and stay tiled. A
    /// localized description doesn't match, and the alert tiles as before.
    func isAlertHeuristic() -> Bool {
        get(Ax.subroleAttr) == kAXDialogSubrole &&
            get(Ax.modalAttr) == true &&
            get(Ax.descriptionAttr) == "alert"
    }

    /// mur — Finder's file-operation progress window ("Moving 3 items to
    /// Trash", copying, emptying the Trash): `AXIdentifier` "Progress",
    /// titled with the destination ("Trash"), a standard window with close
    /// and zoom disabled (`axDumps/finder_move_to_trash_progress.json5`,
    /// recorded live). It took a row of a column, 88pt tall. Finder's
    /// browser windows have no identifier.
    func isFinderProgressHeuristic(_ id: KnownBundleId?) -> Bool {
        id == .finder && get(Ax.identifierAttr) == "Progress"
    }

    /// mur — a window made at one size: a standard window whose zoom button
    /// is disabled and that has no fullscreen button to use (none, or
    /// disabled). ProtonVPN's login window (340x628,
    /// `axDumps/protonvpn_login.json5`, recorded live) took a row of a
    /// column it couldn't fill; so did About This Mac, Calculator, settings
    /// windows, Join Network, picture-in-picture players and Spotify's
    /// miniplayer (their dumps). Read from the window itself every time it
    /// registers, never remembered for its app: the old non-resizable
    /// float measured one window and floated every later window of its
    /// app, ordinary Ghostty windows included. A main window's zoom button
    /// is enabled, and a window of a hidden app or a minimized one is no
    /// standard window, so neither matches.
    func isFixedSizeHeuristic() -> Bool {
        get(Ax.subroleAttr) == kAXStandardWindowSubrole &&
            get(Ax.zoomButtonAttr)?.get(Ax.enabledAttr) == false &&
            get(Ax.fullscreenButtonAttr)?.get(Ax.enabledAttr) != true
    }

    /// mur — a standard window with no fullscreen button to use whose zoom
    /// button doesn't say it's of one size: only asking it tells whether
    /// it takes other widths and heights (`SizeProbe`).
    func mayBeOfOneSize() -> Bool {
        get(Ax.subroleAttr) == kAXStandardWindowSubrole &&
            get(Ax.zoomButtonAttr)?.get(Ax.enabledAttr) != false &&
            get(Ax.fullscreenButtonAttr)?.get(Ax.enabledAttr) != true
    }

    /// mur — why a window floats from the start, as if the user had floated
    /// it: a prompt, a progress report or a window made at one size, not a
    /// window to work in. `nil` for every other window, which tiles.
    func floatsFromStartReason(_ id: KnownBundleId?) -> String? {
        if isAlertHeuristic() { return "an alert" }
        if isFinderProgressHeuristic(id) { return "Finder's progress window" }
        if isFixedSizeHeuristic() { return "a window of one size" }
        return nil
    }

    /// Alternative name: !isPopup
    ///
    /// Why do we need to filter out non-windows?
    /// - "floating by default" workflow
    /// - It's annoying that the focus command treats these popups as floating windows
    func isWindowHeuristic(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) -> Bool {
        // mur — only an AXWindow is a window. A browser's link-hover URL
        // bubble and a tooltip are windows to the window server but
        // `AXHelpTag` to Accessibility (Brave, recorded live).
        if let role = get(Ax.roleAttr), role != kAXWindowRole {
            return false
        }

        if windowLevel != .normalWindow &&
            // Slowly roll out windowLevel for applications for which we have the appropriate dumps
            (id == .slack || id == .chrome || id?.isFirefox == true || id == .braveBrowser || id == .screenstudio || id == .cleanshotx || id == .iterm2)
        {
            return false
        }

        // Just don't do anything with "Ghostty Quick Terminal" windows.
        // Its position and size are managed by the Ghostty itself
        // https://github.com/nikitabobko/AeroSpace/issues/103
        // https://github.com/ghostty-org/ghostty/discussions/3512
        if id == .ghostty && get(Ax.identifierAttr) == "com.mitchellh.ghostty.quickTerminal" {
            return false
        }

        lazy var fullscreenButton = get(Ax.fullscreenButtonAttr)

        if id == .xcode && get(Ax.identifierAttr) == "open_quickly" {
            return false
        }

        if id == .iterm2 && fullscreenButton == nil {
            return false
        }

        if activationPolicy == .accessory && get(Ax.closeButtonAttr) == nil && id != .steam {
            return false
        }

        if id?.isFirefox != true {
            return isWindowHeuristicOld(axApp: axApp, id)
        }

        // Try to filter out incredibly weird popup like AXWindows without any buttons.
        // E.g.
        // - Sonoma (macOS 14) keyboard layout switch (AXSubrole == AXDialog)
        // - IntelliJ context menu (right mouse click)
        // - Telegram context menu (right mouse click)
        // - Share window purple "pill" indicator https://github.com/nikitabobko/AeroSpace/issues/1101. Title is not empty
        // - Tooltips on links mouse hover in browsers (Chrome, Firefox)
        // - Tooltips on buttons (e.g. new tab, Extensions) mouse hover in browsers (Chrome, Firefox). Title is not empty
        // Make sure that the following AXWindow remain windows:
        // - macOS native file picker ("Open..." menu) (subrole == kAXDialogSubrole)
        // - telegram image viewer (subrole == kAXFloatingWindowSubrole)
        // - Finder preview (hit space) (subrole == "Quick Look")
        // - Firefox non-native video fullscreen (about:config -> full-screen-api.macos-native-full-screen -> false, subrole == AXUnknown)
        return get(Ax.closeButtonAttr) != nil ||
            fullscreenButton != nil ||
            get(Ax.zoomButtonAttr) != nil ||
            get(Ax.minimizeButtonAttr) != nil ||

            get(Ax.isFocused) == true ||  // 3 different ways to detect if the window is focused
            get(Ax.isMainAttr) == true ||
            axApp.get(Ax.focusedWindowAttr)?.windowId == self.containingWindowId() ||

            get(Ax.subroleAttr) == kAXStandardWindowSubrole
    }

    private func isWindowHeuristicOld(axApp: AxUiElementMock, _ id: KnownBundleId?) -> Bool { // 0.18.3 hotfix
        lazy var subrole = get(Ax.subroleAttr)
        lazy var title = get(Ax.titleAttr) ?? ""

        // Try to filter out incredibly weird popup like AXWindows without any buttons.
        // E.g.
        // - Sonoma (macOS 14) keyboard layout switch
        // - IntelliJ context menu (right mouse click)
        // - Telegram context menu (right mouse click)
        if get(Ax.closeButtonAttr) == nil &&
            get(Ax.fullscreenButtonAttr) == nil &&
            get(Ax.zoomButtonAttr) == nil &&
            get(Ax.minimizeButtonAttr) == nil &&

            get(Ax.isFocused) == false &&  // Three different ways to detect if the window is not focused
            get(Ax.isMainAttr) == false &&
            axApp.get(Ax.focusedWindowAttr)?.windowId != containingWindowId() &&

            subrole != kAXStandardWindowSubrole &&
            // Share window purple "pill" indicator has "Window" title https://github.com/nikitabobko/AeroSpace/issues/1101
            (title.isEmpty || title == "Window") // Maybe it doesn't work in non-English locale
        {
            return false
        }
        return subrole == kAXStandardWindowSubrole ||
            subrole == kAXDialogSubrole || // macOS native file picker ("Open..." menu) (kAXDialogSubrole value)
            subrole == kAXFloatingWindowSubrole || // telegram image viewer
            id == .finder && subrole == "Quick Look" // Finder preview (hit space) is a floating window
    }

    func getWindowType(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) -> AxUiElementWindowType {
        .new(
            isWindow: isWindowHeuristic(axApp: axApp, id, activationPolicy, windowLevel),
            isDialog: { isDialogHeuristic(id, windowLevel) },
        )
    }
}
