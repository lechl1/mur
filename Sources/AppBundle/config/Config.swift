import AppKit
import Common
import HotKey
import OrderedCollections

func getDefaultConfigUrlFromProject() -> URL {
    var url = URL(filePath: #filePath)
    check(FileManager.default.fileExists(atPath: url.path))
    while !FileManager.default.fileExists(atPath: url.appending(component: ".git").path) {
        url.deleteLastPathComponent()
    }
    let projectRoot: URL = url
    return projectRoot.appending(component: "docs/config-examples/default-config.toml")
}

var defaultConfigUrl: URL {
    if isUnitTest {
        return getDefaultConfigUrlFromProject()
    } else {
        return Bundle.main.url(forResource: "default-config", withExtension: "toml")
            // Useful for debug builds that are not app bundles
            ?? (FileManager.default.fileExists(atPath: #filePath) ? getDefaultConfigUrlFromProject() : nil)
            // mur — a bundle without the file and away from its source tree
            // (slipway's cask): the compiled-in copy, written out once.
            ?? materializedDefaultConfigUrl()
    }
}

/// `defaultConfigToml` as a file, for the callers that need one (copying it
/// to a new config, opening it in an editor). Rewritten when it differs, so
/// an update's new defaults show.
private func materializedDefaultConfigUrl() -> URL {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/mur/default-config.toml")
    if (try? String(contentsOf: url, encoding: .utf8)) != defaultConfigToml {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? defaultConfigToml.write(to: url, atomically: true, encoding: .utf8)
    }
    return url
}

@MainActor let defaultConfig: Config = {
    let parsedConfig = parseConfig(defaultConfigToml)
    if !parsedConfig.errors.isEmpty {
        die("Can't parse default config: \(parsedConfig.errors)")
    }
    return parsedConfig.config
}()
@MainActor var config: Config = defaultConfig // todo move to Ctx?
@MainActor var configUrl: URL = defaultConfigUrl

struct Config: ConvenienceCopyable {
    var configVersion: Int = 1
    var afterLoginCommand: [any Command] = []
    var afterStartupCommand: [any Command] = []
    var _indentForNestedContainersWithTheSameOrientation: Void = ()
    var enableNormalizationFlattenContainers: Bool = true
    var _nonEmptyWorkspacesRootContainersLayoutOnStartup: Void = ()
    var defaultRootContainerLayout: Layout = .tiles
    var defaultRootContainerOrientation: DefaultContainerOrientation = .auto
    var startAtLogin: Bool = false
    var autoReloadConfig: Bool = false
    var automaticallyUnhideMacosHiddenApps: Bool = false
    var accordionPadding: Int = 30
    var enableNormalizationOppositeOrientationForNestedContainers: Bool = true
    var persistentWorkspaces: OrderedSet<String> = []
    var execOnWorkspaceChange: [String] = [] // todo deprecate
    var keyMapping = KeyMapping()
    var execConfig: ExecConfig = ExecConfig()

    var onFocusChanged: [any Command] = []
    // var onFocusedWorkspaceChanged: [any Command] = []
    var onFocusedMonitorChanged: [any Command] = []

    var gaps: Gaps = .zero
    var workspaceToMonitorForceAssignment: [String: [MonitorDescription]] = [:]
    var modes: [String: Mode] = [:]
    var onWindowDetected: [WindowDetectedCallback] = []
    var onModeChanged: [any Command] = []

    /// mur phase 1 feature flag. When true (the mur default), workspaces
    /// use the columnar grid layout — the model mur exists to provide (see
    /// the "Layout model" note in AGENTS.md and docs/MUR_DESIGN.md). Set to
    /// false to fall back to AeroSpace's tree-based (i3-style) layout.
    var experimentalStackingLayout: Bool = true

    /// mur — when true (the default), windows glide to their cells with
    /// `WindowAnimator`'s spring. Set to false for instant placement, when the
    /// AX-driven animation lags on a given setup.
    var enableWindowAnimations: Bool = true

    /// mur — when true (the mur default), the mouse moving onto another
    /// monitor focuses that monitor's workspace, like a click on it does.
    var focusFollowsMouseAcrossMonitors: Bool = true

    /// mur — how far, in percent, a window moved to another workspace may
    /// change size (width or height) and still join the column at the same
    /// index as a row (`landingOfMovedWindow`).
    var moveToWorkspaceSizeTolerance: Int = 25

    /// mur — the narrowest a tiled window renders, in points: a column in
    /// landscape, a window of a row in portrait
    /// (`StackingLayout.minimumWindowWidth`). 0 turns it off.
    var minimumWindowWidth: Int = 380

    /// mur — how far one key press of `stacking-resize` /
    /// `stacking-resize-lane` moves a column's width or a row's height, in
    /// percent of the screen axis (`StackingResize.keyStep`, clamped to 1…50).
    var resizeStep: Int = 5

    /// mur — a key press of `stacking-resize` / `stacking-resize-lane`
    /// moves the column's width or the row's height to the next multiple of
    /// `resizeStep`, on the closest line of a grid that divides the room the
    /// windows share into `resizeGridDivisions` parts on each axis
    /// (`StackingResize.gridStep`). A mouse resize never snaps.
    var resizeSnapToGrid: Bool = true

    /// mur — how many parts the key-resize grid divides the screen into,
    /// across and down alike (`resizeSnapToGrid`). 0 turns snapping off.
    var resizeGridDivisions: Int = 210

    /// mur — when true (the mur default), on startup mur RELAUNCHES terminal
    /// sessions (Ghostty) whose window is no longer open, in their saved
    /// working directory, resuming `claude` for sessions that were running
    /// it. Set to false to disable the process-spawning relaunch. The
    /// per-window cwd + grid position are always tracked regardless of this
    /// flag (see TerminalSessionStore) so positions restore by cwd.
    var experimentalSessionRestore: Bool = true
}

enum DefaultContainerOrientation: String {
    case horizontal, vertical, auto
}
