@testable import AppBundle
import Common
import Foundation
import HotKey
import XCTest

let projectRoot: URL = {
    var url = URL(filePath: #filePath).absoluteURL
    check(FileManager.default.fileExists(atPath: url.path))
    while !FileManager.default.fileExists(atPath: url.appending(component: ".git").path) {
        url.deleteLastPathComponent()
    }
    return url
}()

@MainActor
func setUpWorkspacesForTests() {
    config = defaultConfig
    configUrl = defaultConfigUrl
    config.enableNormalizationFlattenContainers = false // Make layout tests more predictable
    config.enableNormalizationOppositeOrientationForNestedContainers = false // Make layout tests more predictable
    config.defaultRootContainerOrientation = .horizontal // Make default layout predictable

    // Don't create any bindings and workspaces for tests
    config.modes = [mainModeId: Mode(bindings: [:])]
    config.persistentWorkspaces = []

    explicitlyFloatingWindowIds = []
    ghostWindowIds = []
    placedAtItsSpotIds = []
    startupBatchIds = []
    floatingWindowStore = FloatingWindowStore()
    awayTime = AwayTime()
    backgroundLaunchWindows = BackgroundLaunchWindows()
    unlistedSince = [:]
    focusStack = FocusStack()
    moveSizeMemory = MoveSizeMemory()
    joinedColumnMemory = JoinedColumnMemory()
    preferredSizeStore.forgetAll()
    // Never the user's ~/.config/mur/arrangement.json.
    let arrangementFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("mur-test-arrangement-\(ProcessInfo.processInfo.processIdentifier).json")
    try? FileManager.default.removeItem(at: arrangementFile)
    arrangementStore = ArrangementStore(url: arrangementFile)
    // Under the tests `murStateDirectory` is theirs; every test starts
    // with nothing remembered.
    for name in ["window-memory.json", "terminal-sessions.json"] {
        try? FileManager.default.removeItem(at: murStateDirectory.appendingPathComponent(name))
    }
    windowMemory = WindowMemory()
    terminalSessionStore = TerminalSessionStore()
    lastKnownWindowTitles = [:]
    newInstanceWindowIds = []
    launchedWindowIds = []
    workspaceVisits = WorkspaceVisits()
    forgetLastSweep()
    resetCoordinatedRestoreForTests()
    windowSizeLimits.forgetAll()

    for workspace in Workspace.all {
        for child in workspace.children {
            child.unbindFromParent()
        }
    }
    check(Workspace.get(byName: "setUpWorkspacesForTests").focusWorkspace())
    Workspace.garbageCollectUnusedWorkspaces()
    check(focus.workspace.isEffectivelyEmpty)
    check(focus.workspace === Workspace.all.singleOrNil(), Workspace.all.map(\.description).joined(separator: ", "))
    check(mainMonitor.setActiveWorkspace(focus.workspace))

    TestApp.shared.focusedWindow = nil
    TestApp.shared.windows = []
    installFakeWindowSystem()
    WindowAnimator.shared = WindowAnimator()
}

/// macOS for the fast suite: a fresh `FakeWindowSystem` with `TestApp` running.
@MainActor
func installFakeWindowSystem() {
    let fake = FakeWindowSystem.shared
    fake.reset()
    fake.addApp(pid: TestApp.shared.pid)
    installWindowSystem(fake)
}

extension ParsedCmd {
    var errorOrNil: String? {
        return switch self {
            case .failure(let e): e.msg
            case .cmd, .help: nil
        }
    }

    var cmdOrDie: T { cmdOrNil ?? dieT("\(self)") }
}

func testParseCommandFail(_ command: String, msg expectedMsg: String, exitCode expectedExitCode: Int32, file: String = #filePath, line: Int = #line) {
    let parsed = parseCommand(command)
    switch parsed {
        case .cmd(let command): XCTFail("\(command) isn't supposed to be parcelable")
        case .help: die() // todo test help
        case .failure(let failure):
            assertEquals(failure, .init(expectedMsg, expectedExitCode), file: file, line: line)
    }
}

extension WorkspaceCmdArgs {
    init(target: WorkspaceTarget, autoBackAndForth: Bool? = nil, wrapAround: Bool? = nil) {
        self = WorkspaceCmdArgs(rawArgs: [])
        self.target = .initialized(target)
        self._autoBackAndForth = autoBackAndForth
        self._wrapAround = wrapAround
    }
}

extension MoveNodeToWorkspaceCmdArgs {
    init(target: WorkspaceTarget, wrapAround: Bool? = nil) {
        self = MoveNodeToWorkspaceCmdArgs(rawArgs: [])
        self.target = .initialized(target)
        self._wrapAround = wrapAround
    }

    init(workspace: String) {
        self = MoveNodeToWorkspaceCmdArgs(rawArgs: [])
        self.target = .initialized(.direct(.parse(workspace).getOrDie()))
    }
}

extension HotkeyBinding {
    init(_ modifiers: NSEvent.ModifierFlags, _ keyCode: Key, _ commands: [any Command]) {
        let descriptionWithKeyNotation = modifiers.isEmpty
            ? keyCode.toString()
            : modifiers.toString() + "-" + keyCode.toString()
        self.init(modifiers, keyCode, commands, descriptionWithKeyNotation: descriptionWithKeyNotation)
    }
}
