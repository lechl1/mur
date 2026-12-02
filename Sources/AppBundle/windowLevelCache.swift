import CoreGraphics
import Foundation

/// mur — the window server's list of every window, asked at most ONCE per
/// full refresh and shared by everything in it that needs the list: the
/// window levels of `validateStillPopups` (one per popup) and the ghost
/// check (`updateGhostWindows`). Each used to ask the window server for
/// itself, every refresh.
@MainActor
final class WindowServerListOfRefresh {
    /// `.some(nil)`: asked, and the window server didn't answer.
    private var all: [WindowServerWindow]??
    /// Windows the list has no level for, this refresh: not asked again.
    var levelMisses: Set<UInt32> = []

    func list() -> [WindowServerWindow]? {
        if let all { return all }
        let fresh = windowSystem.windowServerWindows(.all)
        all = .some(fresh)
        return fresh
    }
}

/// Set while a full refresh (`runHeavyCompleteRefreshSession`) checks its
/// popups and ghosts, after it asked the apps. Outside it (registration,
/// the new-window fast path, a command) every call asks the window server
/// afresh: a window registering then may be newer than any list taken
/// before.
@TaskLocal var windowServerListOfRefresh: WindowServerListOfRefresh?

/// Every window the window server lists: the refresh's list inside a full
/// refresh, a fresh one outside.
@MainActor
func windowServerAllWindows() -> [WindowServerWindow]? {
    windowServerListOfRefresh?.list() ?? windowSystem.windowServerWindows(.all)
}

/// Each window's level, kept across refreshes: a window's level is fixed
/// for its life. Filled from the list of EVERY window, so a minimized or
/// hidden popup (off screen) has one too. It used to be rebuilt from the
/// on-screen windows alone on every miss, so each off-screen popup missed,
/// and rebuilt the whole cache, on every refresh.
@MainActor
private var cache: [UInt32: MacOsWindowLevel] = [:]

@MainActor
func getWindowLevel(for windowId: UInt32) -> MacOsWindowLevel? {
    if let existing = cache[windowId] { return existing }
    let refresh = windowServerListOfRefresh
    if refresh?.levelMisses.contains(windowId) == true { return nil }
    guard let list = windowServerAllWindows() else { return nil }
    // Every window listed (the windows not listed any more are gone).
    var result: [UInt32: MacOsWindowLevel] = [:]
    for window in list {
        guard let layer = window.layer else { continue }
        result[window.windowId] = .new(windowLevel: layer)
    }
    cache = result
    if result[windowId] == nil { refresh?.levelMisses.insert(windowId) }
    return result[windowId]
}

enum MacOsWindowLevel: Sendable, Equatable {
    case normalWindow
    case alwaysOnTopWindow
    case unknown(windowLevel: Int)

    static func new(windowLevel: Int) -> MacOsWindowLevel {
        switch windowLevel {
            case 0: .normalWindow
            case 3: .alwaysOnTopWindow
            default: .unknown(windowLevel: windowLevel)
        }
    }

    static func fromJson(_ json: Json) -> MacOsWindowLevel? {
        switch json {
            case .string("normalWindow"): .normalWindow
            case .string("alwaysOnTopWindow"): .alwaysOnTopWindow
            case .int(let int): .new(windowLevel: Int(exactly: int).orDie())
            default: nil
        }
    }

    func toJson() -> Json {
        switch self {
            case .normalWindow: .string("normalWindow")
            case .alwaysOnTopWindow: .string("alwaysOnTopWindow")
            case .unknown(let layerNumber): .int(layerNumber)
        }
    }
}
