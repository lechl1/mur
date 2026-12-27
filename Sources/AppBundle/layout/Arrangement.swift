import AppKit
import Common
import Foundation

/// mur — WHERE EACH WINDOW IS, AS RELATIVE POSITIONS.
///
/// A workspace is saved as an array of columns, each an array of window
/// identities, top to bottom. No lane or slot numbers: those are rewritten
/// by every compaction, and a window remembered as "lane 4" came back
/// wherever lane 4 happened to be. What survives is who it sat beside.
///
/// A window that closes stays in the array as a GHOST. When its app opens a
/// window again (an app restart, mur's own restart), it goes back beside
/// whichever of its old neighbours are still there — under the window that
/// was above it, or in a column of its own next to the column that was
/// beside it.
///
/// Identity (`==`, `hash`) is app + title + cwd only. The other fields are
/// what was true of the window when it was saved, to match it more surely
/// and put it back more exactly; they never make two entries different
/// windows.
struct ArrangedWindow: Codable, Hashable {
    let appId: String
    /// Normalised (`normalizedSessionTitle`), so a terminal's status glyph
    /// doesn't make it a different window.
    let title: String
    /// Terminals only: the cwd tells terminals with similar titles apart.
    var cwd: String?
    /// The window server's id and the app's pid when it was saved. Both
    /// survive mur's own restart (the app keeps running), so a window with
    /// the same pair IS that window, whatever its title says now.
    var windowId: WindowId? = nil
    var pid: Int32? = nil
    /// Its row's weight in the column (`slotWeight`), so rows come back at
    /// their heights.
    var height: CGFloat? = nil
    /// Open when it was saved (false: a ghost). A restart restores the
    /// screen mur quit with, so those entries are claimed before ghosts of
    /// windows closed long ago. nil (older files) counts as open.
    var live: Bool? = nil
    /// Terminals only: the Claude Code conversation it runs
    /// (`ClaudeSessions.swift`). Several terminals in one repo, often rows
    /// of one column, share cwd and app, and a relaunched one is titled
    /// "Claude Code" until the conversation renames it, so only this tells
    /// which saved row is whose.
    var claudeSession: String? = nil
    /// The entry's own name, kept while the window lives and after, as a
    /// ghost: what `relative` is keyed by. Titles change and are shared,
    /// so they can't say which entry another remembers. nil only in files
    /// written before it existed (`load` gives those one).
    var key: String? = nil
    /// mur — WHERE EVERY OTHER WINDOW OF THE WORKSPACE WAS, by `key`:
    /// two columns right, a row up in this column (`RelativeOffset`).
    /// Written at every save for each pair of windows on screen, and kept
    /// for a window that has gone (a ghost) as it was when both were last
    /// open. A returning window is placed against all of them
    /// (`RelativePosition.bestPlacement`), not beside its nearest
    /// neighbour only, and it keeps meaning the same when the columns
    /// between them close or move.
    var relative: [String: RelativeOffset]? = nil
    /// mur — OPEN ON ANOTHER WORKSPACE NOW: the window moved away and
    /// its entry here stays, with what it remembers of this workspace's
    /// windows, so moving it back puts it where it was among them
    /// (`ArrangementStore.relativeOfWindow`). Every workspace a window has
    /// been on keeps one. Not a ghost: no other window takes it (a new
    /// window of the app, the restore's claims), and it goes when its
    /// window closes or comes back (`Arrangement.merge`).
    var away: Bool? = nil
    /// When its window closed (the save that first found it gone), nil
    /// for one still open or saved before this existed. Of an app's
    /// ghosts, a new window of it takes the one closed last
    /// (`ghostCell`): that is where the app's window was a moment ago.
    var closedAt: Date? = nil

    var isAway: Bool { away == true }

    static func newKey() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)) }

    /// Where `other` was seen from this window, from either one's record.
    func offset(to other: ArrangedWindow) -> RelativeOffset? {
        guard let mine = key, let theirs = other.key else { return nil }
        return relative?[theirs] ?? other.relative?[mine]?.inverted
    }

    static func == (a: ArrangedWindow, b: ArrangedWindow) -> Bool {
        a.appId == b.appId && a.title == b.title && a.cwd == b.cwd
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(appId)
        hasher.combine(title)
        hasher.combine(cwd)
    }

    /// The same window as `other` for certain: same app, pid and window id.
    func isSameWindow(as other: ArrangedWindow) -> Bool {
        guard let windowId, let pid else { return false }
        return appId == other.appId && windowId == other.windowId && pid == other.pid
    }

    /// The entry as a ghost; one that was open closed `closedAt`.
    func asGhost(closedAt now: Date? = nil) -> ArrangedWindow {
        var w = self
        if live != false, let now { w.closedAt = now }
        w.live = false
        return w
    }

    func asAway() -> ArrangedWindow {
        var w = asGhost()
        w.away = true
        return w
    }
}

struct ArrangedColumn: Codable, Equatable {
    var width: CGFloat
    var windows: [ArrangedWindow]
}

enum Arrangement {
    struct Path: Hashable {
        let column: Int
        let row: Int
    }

    static func paths(_ columns: [ArrangedColumn]) -> [Path] {
        columns.enumerated().flatMap { c, col in col.windows.indices.map { Path(column: c, row: $0) } }
    }

    /// Pair each live window (by index into `live`) with a saved entry:
    /// the very same window first (`isSameWindow`), then the same
    /// identity, then an unclaimed entry of the same app — the window was
    /// renamed (a browser showing another tab), it is still that window.
    /// An away entry is only ever its own window's.
    static func match(saved: [ArrangedColumn], live: [ArrangedWindow]) -> [Int: Path] {
        let all = paths(saved)
        var taken = Set<Path>()
        var out: [Int: Path] = [:]
        func entry(_ p: Path) -> ArrangedWindow { saved[p.column].windows[p.row] }
        for (i, w) in live.enumerated() {
            if let p = all.first(where: { !taken.contains($0) && entry($0).isSameWindow(as: w) }) {
                out[i] = p
                taken.insert(p)
            }
        }
        let claimable = all.filter { !entry($0).isAway }
        for (i, w) in live.enumerated() where out[i] == nil {
            if let p = claimable.first(where: { !taken.contains($0) && entry($0) == w }) {
                out[i] = p
                taken.insert(p)
            }
        }
        for (i, w) in live.enumerated() where out[i] == nil {
            if let p = claimable.first(where: { !taken.contains($0) && entry($0).appId == w.appId }) {
                out[i] = p
                taken.insert(p)
            }
        }
        return out
    }

    /// The words of a title, lowercased, for `bestTitleMatch`.
    static func titleWords(_ title: String) -> Set<String> {
        Set(title.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init))
    }

    /// mur — WHICH OF AN APP'S SAVED TITLES IS THIS WINDOW, WHEN NONE IS
    /// EQUAL. A browser's title is its tab's, and a tab changes between
    /// restarts: YouTube's "(1) " unread count, "Video playing in
    /// picture-in-picture mode", a reload. The index of the candidate
    /// sharing the largest fraction of words with `title` (Jaccard), not
    /// counting words every candidate has ("Brave"), which say nothing.
    /// nil when no candidate shares a word; ties go to the first.
    static func bestTitleMatch(_ title: String, among candidates: [String]) -> Int? {
        let sets = candidates.map(titleWords)
        let common = sets.count > 1 ? sets.dropFirst().reduce(sets[0]) { $0.intersection($1) } : []
        let mine = titleWords(title).subtracting(common)
        guard !mine.isEmpty else { return nil }
        var best: (index: Int, score: Double)? = nil
        for (i, c) in sets.enumerated() {
            let theirs = c.subtracting(common)
            let shared = mine.intersection(theirs).count
            guard shared > 0 else { continue }
            let score = Double(shared) / Double(mine.union(theirs).count)
            if score > (best?.score ?? 0) { best = (i, score) }
        }
        return best?.index
    }

    /// The live arrangement, with every saved window that isn't live any
    /// more (a ghost) put back beside its old neighbours. `heldElsewhere`
    /// are windows live on another workspace: they moved, so they are no
    /// ghost here. The very same window (`isSameWindow`) keeps its entry
    /// here as an away entry, with what it remembers, among the others;
    /// an away entry stays while its window is still open (`isOpen`, for
    /// one that is on no workspace's screen just now: minimized, hidden)
    /// and goes once it has closed. Returns the columns and, per path, the
    /// index into the flattened `live` of the window there (ghosts and
    /// away entries have none).
    static func merge(
        saved: [ArrangedColumn],
        live: [ArrangedColumn],
        heldElsewhere: [ArrangedWindow] = [],
        isOpen: (WindowId) -> Bool = { _ in false },
        now: Date = .now,
    ) -> (columns: [ArrangedColumn], liveAt: [Path: Int]) {
        let flatLive = live.flatMap(\.windows)
        let liveKeys = Set(flatLive)
        let elsewhereKeys = Set(heldElsewhere)
        func movedAway(_ e: ArrangedWindow) -> Bool {
            if heldElsewhere.contains(where: { e.isSameWindow(as: $0) }) { return true }
            return e.isAway && e.windowId.map(isOpen) == true
        }
        let saved = saved
            .map { col in
                ArrangedColumn(width: col.width, windows: col.windows.compactMap { e -> ArrangedWindow? in
                    if flatLive.contains(where: { e.isSameWindow(as: $0) }) { return e }
                    if movedAway(e) { return e.asAway() }
                    if e.isAway { return nil }
                    return elsewhereKeys.contains(e) && !liveKeys.contains(e) ? nil : e
                })
            }
            .filter { !$0.windows.isEmpty }
        let matched = match(saved: saved, live: flatLive)
        struct Cell {
            let window: ArrangedWindow
            let from: Path?
            let liveIndex: Int?
        }
        var result: [(width: CGFloat, cells: [Cell])] = []
        var i = 0
        for col in live {
            var cells: [Cell] = []
            for var w in col.windows {
                // The live window is the entry it matched: it keeps that
                // entry's key and what the entry remembers.
                if let from = matched[i] {
                    let entry = saved[from.column].windows[from.row]
                    w.key = entry.key
                    w.relative = entry.relative
                }
                if w.key == nil { w.key = ArrangedWindow.newKey() }
                cells.append(Cell(window: w, from: matched[i], liveIndex: i))
                i += 1
            }
            result.append((col.width, cells))
        }
        let held = Set(matched.values)
        func locate(_ p: Path) -> (column: Int, row: Int)? {
            for (c, col) in result.enumerated() {
                if let r = col.cells.firstIndex(where: { $0.from == p }) { return (c, r) }
            }
            return nil
        }
        func locateColumn(_ c: Int) -> Int? {
            saved[c].windows.indices.lazy.compactMap { locate(Path(column: c, row: $0)) }.first?.column
        }
        // An untitled ghost of an app that has a titled entry here is a
        // window caught before it had a title: it says nothing the titled
        // one doesn't, and it was taken first by every later window of the
        // app (the filemanager came back into its column 0 at each install).
        let titledApps = Set((saved.flatMap(\.windows) + flatLive).filter { !$0.title.isEmpty && !$0.isAway }.map(\.appId))
        for p in paths(saved) where !held.contains(p) {
            let col = saved[p.column]
            let entry = col.windows[p.row]
            if entry.title.isEmpty, !entry.isAway, titledApps.contains(entry.appId) { continue }
            let ghost = Cell(window: entry.asGhost(closedAt: now), from: p, liveIndex: nil)
            let known = result.map { $0.cells.map { ghost.window.offset(to: $0.window) } }
            if let spot = RelativePosition.bestPlacement(known) {
                switch spot {
                    case .join(let lane, let slot): result[lane].cells.insert(ghost, at: slot)
                    case .newLane(let at): result.insert((col.width, [ghost]), at: at)
                }
            } else if let a = (0 ..< p.row).reversed().lazy.compactMap({ locate(Path(column: p.column, row: $0)) }).first {
                result[a.column].cells.insert(ghost, at: a.row + 1)
            } else if let b = (p.row + 1 ..< col.windows.count).lazy.compactMap({ locate(Path(column: p.column, row: $0)) }).first {
                result[b.column].cells.insert(ghost, at: b.row)
            } else if let l = (0 ..< p.column).reversed().lazy.compactMap(locateColumn).first {
                result.insert((col.width, [ghost]), at: l + 1)
            } else if let r = (p.column + 1 ..< saved.count).lazy.compactMap(locateColumn).first {
                result.insert((col.width, [ghost]), at: r)
            } else {
                result.append((col.width, [ghost]))
            }
        }
        // What the live windows say of each other now; what they said of
        // the ghosts still here stays as it was when those were open.
        let liveGrid = result.map { $0.cells.filter { $0.liveIndex != nil }.compactMap(\.window.key) }.filter { !$0.isEmpty }
        let now = RelativePosition.offsets(liveGrid)
        let ghostKeys = Set(result.flatMap { $0.cells.filter { $0.liveIndex == nil }.compactMap(\.window.key) })
        let allKeys = Set(result.flatMap { $0.cells.compactMap(\.window.key) })
        for c in result.indices {
            for r in result[c].cells.indices {
                let cell = result[c].cells[r]
                guard let key = cell.window.key else { continue }
                var w = cell.window
                if cell.liveIndex == nil {
                    // A ghost keeps what it saw, of the entries still here.
                    w.relative = w.relative?.filter { allKeys.contains($0.key) }
                } else {
                    var rel = (w.relative ?? [:]).filter { ghostKeys.contains($0.key) }
                    for (other, offset) in now[key] ?? [:] { rel[other] = offset }
                    w.relative = rel
                }
                result[c].cells[r] = Cell(window: w, from: cell.from, liveIndex: cell.liveIndex)
            }
        }
        var liveAt: [Path: Int] = [:]
        for (c, col) in result.enumerated() {
            for (r, cell) in col.cells.enumerated() {
                if let li = cell.liveIndex { liveAt[Path(column: c, row: r)] = li }
            }
        }
        return (result.map { ArrangedColumn(width: $0.width, windows: $0.cells.map(\.window)) }, liveAt)
    }

    /// Where a newly opened window of `appId` goes: the first ghost of that
    /// app, described by the live windows around it (`windowAt` maps a path
    /// to the window there now, nil for a ghost).
    static func ghostCell(
        appId: String,
        title: String? = nil,
        in columns: [ArrangedColumn],
        windowAt: (Path) -> WindowId?,
    ) -> (path: Path, cell: StackingLayout.ParkedCell)? {
        let ghosts = paths(columns).filter {
            let w = columns[$0.column].windows[$0.row]
            return windowAt($0) == nil && w.appId == appId && !w.isAway
        }
        guard let p = bestGhost(ghosts.map { columns[$0.column].windows[$0.row] }, title: title).map({ ghosts[$0] })
        else { return nil }
        let rows = columns[p.column].windows.indices
        func column(_ c: Int) -> [WindowId] {
            columns[c].windows.indices.compactMap { windowAt(Path(column: c, row: $0)) }
        }
        let cell = StackingLayout.ParkedCell(
            above: rows.filter { $0 < p.row }.reversed().compactMap { windowAt(Path(column: p.column, row: $0)) },
            below: rows.filter { $0 > p.row }.compactMap { windowAt(Path(column: p.column, row: $0)) },
            left: (0 ..< p.column).reversed().map(column),
            right: (p.column + 1 ..< columns.count).map(column),
            laneWeight: columns[p.column].width,
            stripTotal: nil,
            relative: relativeIds(of: columns[p.column].windows[p.row], in: columns, windowAt: windowAt),
        )
        return (p, cell)
    }
}

extension Arrangement {
    /// Which of an app's ghosts a new window of it takes: the one with its
    /// title, else the most alike title (`bestTitleMatch`), else the one
    /// closed last, else the first. Taking the first in column order put
    /// every relaunch in the spot of the app's oldest ghost, wherever its
    /// window had been since.
    static func bestGhost(_ ghosts: [ArrangedWindow], title: String?) -> Int? {
        guard !ghosts.isEmpty else { return nil }
        if let title, !title.isEmpty {
            if let i = ghosts.firstIndex(where: { $0.title == title }) { return i }
            if let i = bestTitleMatch(title, among: ghosts.map(\.title)) { return i }
        }
        // `max` keeps the first of equals: without dates, the first.
        return ghosts.indices.max { (ghosts[$0].closedAt ?? .distantPast) < (ghosts[$1].closedAt ?? .distantPast) }
    }

    /// What `entry` remembers of the windows on screen now, by their ids
    /// (`windowAt`, nil for a ghost).
    static func relativeIds(
        of entry: ArrangedWindow,
        in columns: [ArrangedColumn],
        windowAt: (Path) -> WindowId?,
    ) -> [WindowId: RelativeOffset] {
        var out: [WindowId: RelativeOffset] = [:]
        for p in paths(columns) {
            guard let id = windowAt(p), let offset = entry.offset(to: columns[p.column].windows[p.row]) else { continue }
            out[id] = offset
        }
        return out
    }
}

/// Persisted to `~/.config/mur/arrangement.json`.
final class ArrangementStore {
    private(set) var workspaces: [String: [ArrangedColumn]] = [:]
    /// The window at each path, as of the last capture (or claim).
    private var liveIds: [String: [Arrangement.Path: WindowId]] = [:]
    /// Entries already handed to a window by the restore this run.
    private var claimed: Set<String> = []
    private let url: URL

    init(url: URL = ArrangementStore.defaultURL()) {
        self.url = url
        load()
    }

    static func defaultURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mur/arrangement.json")
    }

    /// Entries a window may claim (away entries are their windows' own).
    var entryCount: Int { workspaces.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.windows.count { !$0.isAway } } } }

    /// How many of `appId`'s windows were open at the last save (ghosts
    /// excluded): the windows of it a restore is waiting for.
    func openEntryCount(appId: String) -> Int {
        workspaces.values.reduce(0) { sum, columns in
            sum + columns.reduce(0) { $0 + $1.windows.count(where: { $0.appId == appId && $0.live != false }) }
        }
    }

    /// Record the live layout. `ids` mirrors `live` (same shape). While
    /// `restoring`, the saved arrangement is the one being restored and
    /// must not be overwritten by a half-built screen: only learn which
    /// window is which entry.
    func update(
        live: [String: [ArrangedColumn]],
        ids: [String: [[WindowId]]],
        restoring: Bool,
        isOpen: (WindowId) -> Bool = { _ in false },
    ) {
        for (ws, cols) in live {
            let flatIds = (ids[ws] ?? []).flatMap { $0 }
            let saved = workspaces[ws] ?? []
            var at: [Arrangement.Path: WindowId] = [:]
            if restoring {
                // An away entry's window is on this workspace only because
                // every window starts on the active one.
                for (i, p) in Arrangement.match(saved: saved, live: cols.flatMap(\.windows))
                    where i < flatIds.count && !saved[p.column].windows[p.row].isAway
                {
                    at[p] = flatIds[i]
                }
            } else {
                let elsewhere = live.filter { $0.key != ws }.values.flatMap { $0.flatMap(\.windows) }
                let merged = Arrangement.merge(saved: saved, live: cols, heldElsewhere: elsewhere, isOpen: isOpen)
                workspaces[ws] = merged.columns
                for (p, i) in merged.liveAt where i < flatIds.count { at[p] = flatIds[i] }
            }
            liveIds[ws] = at
        }
        if !restoring {
            // A workspace with nothing open keeps its ghosts, minus windows
            // that are open somewhere else now.
            let allLive = live.values.flatMap { $0.flatMap(\.windows) }
            for ws in workspaces.keys where live[ws] == nil {
                workspaces[ws] = Arrangement.merge(saved: workspaces[ws] ?? [], live: [], heldElsewhere: allLive, isOpen: isOpen).columns
                liveIds[ws] = [:]
            }
            save()
        }
    }

    /// The ghost of `appId` on `workspace` a window titled `title` takes
    /// (`bestGhost`), as a cell to place a new
    /// window in; marks it held by `windowId`.
    func takeGhostCell(
        appId: String,
        title: String? = nil,
        workspace: String,
        windowId: WindowId,
        isPlaced: (WindowId) -> Bool,
    ) -> StackingLayout.ParkedCell? {
        let ids = liveIds[workspace] ?? [:]
        guard let found = Arrangement.ghostCell(
            appId: appId,
            title: title,
            in: workspaces[workspace] ?? [],
            windowAt: { ids[$0].flatMap { isPlaced($0) ? $0 : nil } },
        ) else { return nil }
        liveIds[workspace, default: [:]][found.path] = windowId
        return found.cell
    }

    /// How many of `appId`'s entries are ghosts (no placed window holds
    /// them): the windows a freshly launched app may be bringing back.
    func ghostCount(appId: String, isPlaced: (WindowId) -> Bool) -> Int {
        workspaces.reduce(0) { sum, entry in
            let ids = liveIds[entry.key] ?? [:]
            return sum + Arrangement.paths(entry.value).count { p in
                let w = entry.value[p.column].windows[p.row]
                return w.appId == appId && !w.isAway && !(ids[p].map(isPlaced) ?? false)
            }
        }
    }

    /// The workspace a window of `appId` titled `title` had before its app
    /// quit — see `workspaceOfRelaunchedApp`. Only ghosts count: an entry
    /// whose window is still placed is somebody else. The ghost with the
    /// same title wins; without one (an app whose window has no title yet)
    /// the app's ghosts decide if they're all on one workspace.
    func ghostWorkspace(appId: String, title: String, isPlaced: (WindowId) -> Bool) -> String? {
        var ghosts: [(workspace: String, title: String)] = []
        for ws in workspaces.keys.sorted() {
            let columns = workspaces[ws] ?? []
            let ids = liveIds[ws] ?? [:]
            for p in Arrangement.paths(columns) {
                let w = columns[p.column].windows[p.row]
                guard w.appId == appId, !w.isAway, !(ids[p].map(isPlaced) ?? false) else { continue }
                ghosts.append((ws, w.title))
            }
        }
        if !title.isEmpty, let hit = ghosts.first(where: { $0.title == title }) { return hit.workspace }
        if let i = Arrangement.bestTitleMatch(title, among: ghosts.map(\.title)) { return ghosts[i].workspace }
        let names = Set(ghosts.map(\.workspace))
        return names.count == 1 ? names.first : nil
    }

    /// The restore's lookup: the saved entry for this window, across all
    /// workspaces (sorted, so it's stable). Same identity first; for a
    /// terminal the same cwd next; then any entry of the app (`isAppGuess`).
    /// Each entry is handed out once per run, with the width its column had.
    struct Claim {
        let workspace: String
        let path: Arrangement.Path
        let isAppGuess: Bool
        /// The width of the column it was saved in.
        let width: CGFloat
        /// Its row's saved weight, if the file has one.
        var height: CGFloat? = nil
        /// The entry, for what it remembers of the others (`relative`).
        var entry: ArrangedWindow? = nil
    }

    func claim(_ w: ArrangedWindow) -> Claim? { claimAll([w])[0] }

    /// `claim` for a whole restore batch, in passes: the entry saved for the
    /// very same window (pid + window id, `isSameWindow`) first, then every
    /// window's own entry (same identity), then a terminal's cwd, and only
    /// then the app guesses. Within a pass, entries open at the last save
    /// come before ghosts, and a cwd or app match takes the most alike
    /// title, not the first: two terminals in one repo used to take two
    /// ghost entries of that cwd in other columns, and two rows of one
    /// column came back as two columns. Claiming one window at a time let a window whose title
    /// had changed (a browser tab that reloaded) take, as its app guess, the
    /// entry another window of the app was about to match exactly; that one
    /// then guessed too, and two Brave windows swapped workspaces. A guess
    /// takes the app's entry whose title is most alike (`bestTitleMatch`),
    /// not the first in workspace-name order.
    func claimAll(_ windows: [ArrangedWindow]) -> [Claim?] {
        var out = [Claim?](repeating: nil, count: windows.count)
        typealias Entry = (ws: String, path: Arrangement.Path, entry: ArrangedWindow)
        func free() -> [Entry] {
            var open: [Entry] = []
            var ghosts: [Entry] = []
            for ws in workspaces.keys.sorted() {
                let columns = workspaces[ws] ?? []
                for p in Arrangement.paths(columns) where !claimed.contains(Self.claimKey(ws, p)) {
                    let entry: Entry = (ws, p, columns[p.column].windows[p.row])
                    // Its window is open on another workspace: not one to restore here.
                    if entry.entry.isAway { continue }
                    if entry.entry.live == false { ghosts.append(entry) } else { open.append(entry) }
                }
            }
            return open + ghosts
        }
        func mostAlike(_ title: String, _ candidates: [Entry]) -> Entry? {
            guard !candidates.isEmpty else { return nil }
            return candidates[Arrangement.bestTitleMatch(title, among: candidates.map(\.entry.title)) ?? 0]
        }
        func take(_ i: Int, _ pick: Entry, guess: Bool) {
            claimed.insert(Self.claimKey(pick.ws, pick.path))
            out[i] = Claim(
                workspace: pick.ws, path: pick.path, isAppGuess: guess,
                width: workspaces[pick.ws]![pick.path.column].width, height: pick.entry.height,
                entry: pick.entry,
            )
        }
        for (i, w) in windows.enumerated() {
            if let pick = free().first(where: { $0.entry.isSameWindow(as: w) }) { take(i, pick, guess: false) }
        }
        for (i, w) in windows.enumerated() where out[i] == nil && w.claudeSession != nil {
            if let pick = free().first(where: { $0.entry.claudeSession == w.claudeSession && $0.entry.appId == w.appId }) {
                take(i, pick, guess: false)
            }
        }
        for (i, w) in windows.enumerated() where out[i] == nil {
            if let pick = free().first(where: { $0.entry == w }) { take(i, pick, guess: false) }
        }
        for (i, w) in windows.enumerated() where out[i] == nil && w.cwd != nil {
            if let pick = mostAlike(w.title, free().filter { $0.entry.appId == w.appId && $0.entry.cwd == w.cwd }) {
                take(i, pick, guess: false)
            }
        }
        for (i, w) in windows.enumerated() where out[i] == nil {
            if let pick = mostAlike(w.title, free().filter { $0.entry.appId == w.appId }) { take(i, pick, guess: true) }
        }
        return out
    }

    /// Where `entry` was relative to the windows placed on `workspace` that
    /// the arrangement knows (by the last capture or claim), by window id.
    func relativeToPlaced(_ entry: ArrangedWindow, workspace: String, isPlaced: (WindowId) -> Bool) -> [WindowId: RelativeOffset] {
        let ids = liveIds[workspace] ?? [:]
        return Arrangement.relativeIds(
            of: entry, in: workspaces[workspace] ?? [],
            windowAt: { ids[$0].flatMap { isPlaced($0) ? $0 : nil } },
        )
    }

    /// mur — WHERE A WINDOW MOVED BACK TO `workspace` WAS AMONG ITS
    /// WINDOWS: its entry there (the one the last capture saw it in, or
    /// the away entry it left behind), as offsets to the windows placed
    /// there now. nil when the workspace has no entry for it or none of
    /// the windows it remembers is there.
    func relativeOfWindow(
        _ windowId: WindowId,
        pid: Int32?,
        on workspace: String,
        isPlaced: (WindowId) -> Bool,
    ) -> [WindowId: RelativeOffset]? {
        let columns = workspaces[workspace] ?? []
        let ids = liveIds[workspace] ?? [:]
        let path = ids.first(where: { $0.value == windowId })?.key ?? Arrangement.paths(columns).first { p in
            let w = columns[p.column].windows[p.row]
            return w.isAway && w.windowId == windowId && (pid == nil || w.pid == nil || w.pid == pid)
        }
        guard let path else { return nil }
        let offsets = Arrangement.relativeIds(
            of: columns[path.column].windows[path.row], in: columns,
            windowAt: { ids[$0].flatMap { $0 != windowId && isPlaced($0) ? $0 : nil } },
        )
        return offsets.isEmpty ? nil : offsets
    }

    private static func claimKey(_ ws: String, _ p: Arrangement.Path) -> String { "\(ws)|\(p.column)|\(p.row)" }

    private struct OnDisk: Codable {
        // periphery:ignore - the on-disk schema marker.
        var version = 1
        let workspaces: [String: [ArrangedColumn]]
    }

    func load() {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(OnDisk.self, from: data) else { return }
        workspaces = decoded.workspaces.mapValues { columns in
            columns.map { col in
                ArrangedColumn(width: col.width, windows: col.windows.map { w in
                    var w = w
                    if w.key == nil { w.key = ArrangedWindow.newKey() }
                    return w
                })
            }
        }
    }

    /// The bytes last written (or read): a save that would write the same
    /// is skipped. Every move saves (`persistLayoutNow`).
    private var lastSaved: Data? = nil

    func save() {
        // Sorted keys: a dictionary's order differs from one save to the next.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(OnDisk(workspaces: workspaces)), data != lastSaved else { return }
        try? writePrivately(data, to: url)
        lastSaved = data
    }
}

/// A `var` so the tests put one in a temporary file instead of the user's.
@MainActor var arrangementStore = ArrangementStore()

/// The identity mur saves a window under.
@MainActor
func arrangedWindow(_ window: Window, claudeSession: String? = nil) async -> ArrangedWindow {
    let raw = (try? await window.title) ?? ""
    let cwd = isSessionRestoreTerminal(window) ? await resolveTerminalCwd(window) : nil
    return arrangedWindow(window, title: raw, cwd: cwd, claudeSession: claudeSession)
}

/// The identity of `window`, from a title and cwd already read.
@MainActor
func arrangedWindow(_ window: Window, title raw: String, cwd: String?, claudeSession: String?) -> ArrangedWindow {
    ArrangedWindow(
        appId: window.app.rawAppBundleId ?? "", title: normalizedSessionTitle(raw) ?? raw, cwd: cwd,
        windowId: window.windowId, pid: (window as? MacWindow)?.macApp.pid, live: true, claudeSession: claudeSession,
    )
}

/// Save every workspace's columns as relative positions, from the sweep's
/// `snapshot`. A window the snapshot has no title for is left out (its
/// entry stays, as a ghost beside its neighbours) rather than saved
/// under a blank title.
@MainActor
func captureArrangement(_ snapshot: WindowStateSnapshot, into store: ArrangementStore = arrangementStore) {
    // The Claude scan missed its deadline: saving now would drop every
    // terminal's conversation from its entry.
    guard snapshot.claudeCwds != nil else { return }
    var live: [String: [ArrangedColumn]] = [:]
    var ids: [String: [[WindowId]]] = [:]
    for workspace in Workspace.all {
        let layout = workspace.stackingLayout
        var cols: [ArrangedColumn] = []
        var idCols: [[WindowId]] = []
        for lane in layout.usedLanes {
            var windows: [ArrangedWindow] = []
            var idCol: [WindowId] = []
            for id in layout.windows(in: lane) where layout.placements[id]?.lane0 == lane {
                guard let window = Window.get(byId: id), let slot = layout.placements[id]?.slot0,
                      let title = snapshot.titles[id] else { continue }
                var arranged = arrangedWindow(
                    window, title: title,
                    cwd: isSessionRestoreTerminal(window) ? snapshot.cwds[id] : nil,
                    claudeSession: snapshot.conversations[id],
                )
                arranged.height = layout.slotWeight(lane: lane, slot: slot)
                windows.append(arranged)
                idCol.append(id)
            }
            guard !windows.isEmpty else { continue }
            cols.append(ArrangedColumn(width: layout.laneWeight(lane: lane), windows: windows))
            idCols.append(idCol)
        }
        if !cols.isEmpty {
            live[workspace.name] = cols
            ids[workspace.name] = idCols
        }
    }
    // Cancelled, a sweep gives up before saving (`persistWindowStateNow`).
    if Task.isCancelled { return }
    store.update(live: live, ids: ids, restoring: isRestoringWindowState, isOpen: { Window.get(byId: $0) != nil })
}
