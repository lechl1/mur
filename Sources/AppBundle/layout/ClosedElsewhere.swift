import AppKit
import Common

/// mur — A WINDOW CLOSED ON A WORKSPACE THE USER ISN'T ON COMES BACK THERE.
///
/// The user closes windows where they are. A tiled window that goes away on
/// another workspace was closed by something else: an app restarting, an
/// update (depot), a script. Each such close is remembered with everything
/// that can recognise the window again (bundle id, app name, binary name,
/// title, pid) and where it was (workspace, column, row, the windows around
/// it). A window that then opens on the workspace the user is on, within
/// `span`, goes back there (`take`):
///
/// - The app matches by bundle id, or, when the id changed (a renamed or
///   re-signed build), by app name or binary name.
/// - A close matching on app AND title beats one matching on either. A
///   match on the app alone (the new window's title differs, or isn't set
///   yet) counts only once the closed window's process is gone: that's a
///   restart, while a new window of an app still running is the user's.
/// - A match on the title alone counts, whatever the app.
/// - One candidate is taken as it is; among several, the best match, then
///   the most recent close. Taken: each close brings back one window.
///
/// The records are kept on disk (`~/.config/mur/closed-elsewhere.json`),
/// written `saveDelay` after a change, and at once when mur quits (`flush`),
/// so a mur restarted meanwhile (an update of mur itself) still knows them.
/// Not on every change: an app quitting with ten windows on other
/// workspaces encoded and wrote the file ten times on the main thread.
@MainActor
final class ClosedElsewhere {
    /// Long enough for a quit, a reinstall and a reopen.
    static let span: TimeInterval = 600

    /// Where the records live; nil keeps them in memory only (tests).
    private let url: URL?
    /// How long a change waits to be written, gathering the ones after it.
    private let saveDelay: Duration
    private var pendingSave: Task<Void, Never>?
    /// The user's time away, which doesn't count against `span`.
    var away: @MainActor () -> AwayTime = { awayTime }

    init(url: URL? = nil, at now: Date = .now, saveDelay: Duration = .milliseconds(500)) {
        self.url = url
        self.saveDelay = saveDelay
        guard let url, let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        entries = decoded
        prune(now)
    }

    static func defaultURL() -> URL {
        murStateDirectory.appendingPathComponent("closed-elsewhere.json")
    }

    /// What recognises a window's app across a restart.
    struct AppIdentity: Codable, Equatable {
        var bundleId: String?
        var name: String?
        var binary: String?

        /// The same bundle id; when the id differs or is missing, the same
        /// app name or binary name.
        func isSameApp(as other: AppIdentity) -> Bool {
            if let a = bundleId, let b = other.bundleId, a == b { return true }
            if let a = name, let b = other.name, !a.isEmpty, a == b { return true }
            if let a = binary, let b = other.binary, !a.isEmpty, a == b { return true }
            return false
        }
    }

    /// Where a closed window was.
    struct Spot: Codable {
        let workspace: String
        /// Index among the workspace's columns, and row in that column.
        let column: Int
        let row: Int
        /// It shared its column with other windows.
        let hadColumnMates: Bool
        /// The windows around it (`StackingLayout.cell(of:)`), tried first:
        /// indices shift as other windows come and go.
        let cell: StackingLayout.ParkedCell?
    }

    struct Entry: Codable {
        let app: AppIdentity
        let pid: Int32
        /// Normalised (`matchingTitle`); nil when it had none.
        let title: String?
        let spot: Spot
        let at: Date
    }

    private(set) var entries: [Entry] = []

    func noteClosed(app: AppIdentity, pid: Int32, title: String?, spot: Spot, at now: Date = .now) {
        prune(now)
        entries.append(Entry(app: app, pid: pid, title: title.flatMap(matchingTitle), spot: spot, at: now))
        scheduleSave()
    }

    /// The spot a window of `app` titled `title` goes back to, if any; see
    /// the type's note. `isRunning` says whether a pid is still alive.
    func take(app: AppIdentity, title: String?, isRunning: (Int32) -> Bool, at now: Date = .now) -> Spot? {
        prune(now)
        let title = title.flatMap(matchingTitle)
        func score(_ e: Entry) -> Int? {
            let sameApp = e.app.isSameApp(as: app)
            let sameTitle = title != nil && e.title == title
            if sameApp && sameTitle { return 2 }
            if sameTitle { return 1 }
            if sameApp && !isRunning(e.pid) { return 1 }
            return nil
        }
        let best = entries.indices
            .compactMap { i in score(entries[i]).map { (i: i, score: $0) } }
            .max { ($0.score, entries[$0.i].at) < ($1.score, entries[$1.i].at) }
        guard let best else { return nil }
        let spot = entries.remove(at: best.i).spot
        scheduleSave()
        return spot
    }

    /// Write a save still waiting for its delay now: mur is quitting, and the
    /// waiting task would die with it.
    func flush() {
        guard let pending = pendingSave else { return }
        pending.cancel()
        pendingSave = nil
        save()
    }

    private func prune(_ now: Date) {
        // Time away doesn't count (`AwayTime`).
        let away = away()
        entries.removeAll { away.presentTime(from: $0.at, to: now) > Self.span }
    }

    /// One write for every change in the next `saveDelay`.
    private func scheduleSave() {
        guard url != nil, pendingSave == nil else { return }
        pendingSave = Task { @MainActor [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard let self, !Task.isCancelled else { return }
            pendingSave = nil
            save()
        }
    }

    private func save() {
        guard let url else { return }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? writePrivately(data, to: url)
    }
}

@MainActor let closedElsewhere = ClosedElsewhere(url: isUnitTest ? nil : ClosedElsewhere.defaultURL())

/// The spot a window registering now goes back to, taken from `store`. A
/// popup takes none: it never gets a tile, and Brave's link-hover bubble,
/// opening right after Brave restarted, matched a closed Brave window on
/// the app alone and took its spot from the real window.
@MainActor
func takeClosedElsewhereSpot(
    windowType: AxUiElementWindowType,
    app: ClosedElsewhere.AppIdentity,
    title: String?,
    from store: ClosedElsewhere = closedElsewhere,
    isRunning: ((Int32) -> Bool)? = nil,
) -> ClosedElsewhere.Spot? {
    if windowType == .popup { return nil }
    return store.take(app: app, title: title, isRunning: isRunning ?? { isProcessRunning($0) })
}

/// A title as `ClosedElsewhere` compares it: accents and umlauts folded to
/// the plain letter (ü → u), only letters, numbers and whitespace kept,
/// every run of whitespace one ASCII space, trimmed. A terminal's status
/// glyph, a separator an app changed ("—" or "-") or a run of spaces then
/// doesn't make it another window. nil when nothing is left.
func matchingTitle(_ raw: String) -> String? {
    let folded = raw.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    let kept = folded.unicodeScalars.map { c -> Character in
        if CharacterSet.letters.contains(c) || CharacterSet.decimalDigits.contains(c) { return Character(c) }
        return " "
    }
    let words = String(kept).split(separator: " ", omittingEmptySubsequences: true)
    return words.isEmpty ? nil : words.joined(separator: " ")
}

/// The spot a window registering right now goes back to: chosen with its
/// workspace in `getOrRegister`, used by the grid mount.
@MainActor var returningWindowSpots: [WindowId: ClosedElsewhere.Spot] = [:]

/// The last title read for each window: a closed window can't be asked.
/// Written at registration and on every state save
/// (`persistWindowStateNow` reads every tiled window's title).
@MainActor var lastKnownWindowTitles: [WindowId: String] = [:]

extension ClosedElsewhere.AppIdentity {
    @MainActor init(_ app: any AbstractApp) {
        self.init(
            bundleId: app.rawAppBundleId,
            name: app.name,
            binary: app.execPath.map { URL(fileURLWithPath: $0).lastPathComponent },
        )
    }
}

/// Is the process `pid` still running?
@MainActor
func isProcessRunning(_ pid: Int32) -> Bool {
    windowSystem.isProcessRunning(pid)
}

/// Remember a tiled window closing on a workspace the user isn't on.
/// Call before the window leaves the grid.
@MainActor
func noteClosedElsewhere(_ window: Window, workspace: Workspace) {
    let layout = workspace.stackingLayout
    guard let span = layout.placements[window.windowId],
          let column = layout.usedLanes.firstIndex(of: span.lane0) else { return }
    let spot = ClosedElsewhere.Spot(
        workspace: workspace.name,
        column: column,
        row: span.slot0,
        hadColumnMates: layout.slotCount(in: span.lane0) > 1,
        cell: layout.cell(of: window.windowId),
    )
    closedElsewhere.noteClosed(
        app: ClosedElsewhere.AppIdentity(window.app),
        pid: window.app.pid,
        title: lastKnownWindowTitles[window.windowId],
        spot: spot,
    )
}

/// Put a returning window back at its spot: beside the windows that were
/// around it, else at its column and row. `false` when it has no spot.
@MainActor
func placeReturningWindow(_ windowId: WindowId, in workspace: Workspace) -> Bool {
    guard let spot = returningWindowSpots.removeValue(forKey: windowId), spot.workspace == workspace.name else { return false }
    let layout = workspace.stackingLayout
    if let cell = spot.cell, layout.placeBeside(windowId, cell) { return true }
    layout.placeAt(
        windowId, column: spot.column, row: spot.row, ownColumn: !spot.hadColumnMates,
        laneWeight: spot.cell?.laneWeight ?? StackingLayout.defaultColumnWidth,
    )
    return layout.placements[windowId] != nil
}
