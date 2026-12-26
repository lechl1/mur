import AppKit
import Common
import Foundation

/// mur — terminal session restore (inspired by naru's Konsole restore).
///
/// A terminal window's **working directory** is read from its AX
/// represented-document URL (`Ax.documentAttr` → `file://…`); terminals with
/// shell integration (Ghostty, Terminal.app, iTerm2, …) set it. That cwd is
/// the stable session identity — window ids and titles change, the cwd does
/// not — so mur keys sessions by cwd, exactly like naru matches restored
/// terminals by cwd.
///
/// Two things are persisted per terminal window: its cwd + grid position
/// (so a reopened window restores to the same cell by cwd, more reliably
/// than by title), and whether `claude` was running in it (so a relaunch can
/// resume it). On startup, if `experimental-session-restore` is on, a saved
/// session whose window is no longer open is relaunched in its cwd.

/// A persisted terminal session: one per terminal window, grouped by cwd.
struct TerminalSession: Codable, Equatable {
    enum Kind: String, Codable { case shell, claude }
    let cwd: String
    let kind: Kind
    let workspace: String
    let lane0: Int
    let lane1: Int
    let slot0: Int
    let slot1: Int
    /// The Claude Code conversation this terminal was running, as its
    /// transcript id. `nil` for shells and for a claude whose transcript
    /// mur couldn't resolve — a plain `claude --resume` (the picker) is the
    /// fallback then. Optional in the on-disk format, so files written
    /// before this field load fine.
    let claudeSessionId: String?
    /// The window title when last captured, normalised by `normalizedSessionTitle`.
    /// A Claude Code window has no cwd to match on (no shell integration), but
    /// its title is the conversation's name and survives a reload. Optional so
    /// files written before this field load fine.
    let title: String?

    init(cwd: String, kind: Kind, workspace: String, span: TileSpan, claudeSessionId: String? = nil, title: String? = nil) {
        self.cwd = cwd
        self.kind = kind
        self.workspace = workspace
        self.lane0 = span.lane0
        self.lane1 = span.lane1
        self.slot0 = span.slot0
        self.slot1 = span.slot1
        self.claudeSessionId = claudeSessionId
        self.title = title
    }

    var span: TileSpan { TileSpan(lane0: lane0, lane1: lane1, slot0: slot0, slot1: slot1) }
}

@MainActor let terminalSessionStore = TerminalSessionStore()

/// Saved sessions, grouped by cwd. A LIST per cwd, not one entry: several
/// terminals in one repo is normal, and a single slot per cwd made every
/// one of them restore into the same cell (the last one captured), so on
/// each restart the columns collapsed into rows of one column.
final class TerminalSessionStore {
    private(set) var byCwd: [String: [TerminalSession]] = [:]
    private let url: URL

    init(url: URL = TerminalSessionStore.defaultURL()) {
        self.url = url
        load()
    }

    static func defaultURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("mur", isDirectory: true)
            .appendingPathComponent("terminal-sessions.json")
    }

    /// Every session saved for `cwd`, in screen order (workspace, column, row).
    func sessions(cwd: String) -> [TerminalSession] { byCwd[cwd] ?? [] }
    /// Replace everything saved for `cwd` with the terminals open there now.
    func replace(cwd: String, with sessions: [TerminalSession]) {
        byCwd[cwd] = sessions.sorted { ($0.workspace, $0.lane0, $0.slot0) < ($1.workspace, $1.lane0, $1.slot0) }
    }
    func forget(cwd: String) { byCwd.removeValue(forKey: cwd) }
    var all: [TerminalSession] { byCwd.values.flatMap(\.self) }

    func load() {
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONDecoder().decode([TerminalSession].self, from: data) else { return }
        byCwd = [:]
        for (cwd, group) in Dictionary(grouping: arr, by: \.cwd) { replace(cwd: cwd, with: group) }
    }

    /// The bytes last written: a save that would write the same is skipped.
    private var lastSaved: Data? = nil

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(all), data != lastSaved else { return }
        try? writePrivately(data, to: url)
        lastSaved = data
    }
}

/// mur — saved sessions already handed to a window during this run's
/// restore, so two terminals in one cwd get one saved cell each instead of
/// both getting the first.
@MainActor private var claimedTerminalSessions: [TerminalSession] = []

/// Hand `window` (a terminal in `cwd`) its saved session: the one whose
/// title matches, else the next one in screen order nobody claimed yet.
@MainActor
func claimTerminalSession(cwd: String, title: String) -> TerminalSession? {
    guard let pick = pickTerminalSession(
        from: terminalSessionStore.sessions(cwd: cwd), claimed: claimedTerminalSessions, title: title,
    ) else { return nil }
    claimedTerminalSessions.append(pick)
    return pick
}

/// The choice behind `claimTerminalSession`. The TITLE is what tells the
/// terminals in one cwd apart (a claude window is titled with its
/// conversation), so an unclaimed session with the same normalised title
/// wins; screen order is only the fallback when no title matches.
func pickTerminalSession(from saved: [TerminalSession], claimed: [TerminalSession], title: String) -> TerminalSession? {
    let free = saved.filter { !claimed.contains($0) }
    let normalized = normalizedSessionTitle(title)
    return free.first { normalized != nil && $0.title == normalized } ?? free.first
}

/// Bundle ids treated as terminals for session restore. Ghostty is the
/// verified target (its window exposes cwd via AXDocument); extend as other
/// terminals are confirmed to do the same.
@MainActor let sessionRestoreTerminalBundleIds: Set<String> = [
    "com.mitchellh.ghostty",
]

// The window is spawned via `open -na <app> --args <argv>`.
@MainActor let sessionRestoreGhosttyAppPath = "/Applications/Ghostty.app"

/// mur — Ghostty's arguments for relaunching `session`: a window of the
/// user's own login shell in its cwd, and for a claude session
/// `claude --dangerously-skip-permissions --resume <id>` TYPED into that shell (`--input`), the way layout
/// templates launch a command. Never `-e claude`: Ghostty runs that without
/// the user's shell, with the PATH of whoever ran `open`, and mur started at
/// login or from Finder has launchd's (`/usr/bin:/bin:/usr/sbin:/sbin`), so
/// `claude` (in `~/.local/bin`) wasn't found, the surface closed at once and
/// that Ghostty instance quit: after a forced restart not one claude
/// terminal came back. Typed into the shell it gets the user's PATH and
/// aliases, shell integration (so mur reads the window's cwd), and the
/// window stays a shell when claude exits. The command is read from
/// `inputFile` (`RelaunchInput.swift`), which mur empties once it has been
/// typed: given as `--input=<command>` it was the instance's configuration,
/// and every window opened in it later (⌘N) resumed the conversation again.
/// Without a file (it couldn't be written) the command goes inline.
func terminalRelaunchArguments(_ session: TerminalSession, inputFile: URL? = nil) -> [String] {
    var argv = ["--working-directory=" + session.cwd]
    if let command = terminalRelaunchCommand(session) {
        argv.append(inputFile.map { "--input=path:" + $0.path } ?? "--input=" + command)
    }
    return argv
}

/// What a relaunched terminal types into its shell: `nil` for a shell.
func terminalRelaunchCommand(_ session: TerminalSession) -> String? {
    guard session.kind == .claude else { return nil }
    // A bare `--resume` opens the session PICKER; the id resumes THE conversation.
    // Restored conversations skip the permission prompts, as the user runs claude.
    let command = ["claude", "--dangerously-skip-permissions", "--resume"] + (session.claudeSessionId.map { [$0] } ?? [])
    return command.joined(separator: " ") + "\n"
}

/// mur — record every open terminal's session in one pass: one process scan
/// for the whole sweep instead of one per window. Called from
/// `persistWindowStateNow` after windows open and after moves, so a session
/// whose cwd wasn't published yet at open time still lands on disk.
@MainActor
func captureAllTerminalSessions(_ snapshot: WindowStateSnapshot, into store: TerminalSessionStore = terminalSessionStore) async {
    // The Claude scan missed its deadline: keep what was saved rather
    // than save every claude terminal as a shell.
    guard let claude = snapshot.claudeCwds else { return }
    // Each window's own conversation (`ClaudeSessions.swift`). Without
    // Claude Code's per-process records (an older Claude Code) the newest
    // transcript of the cwd is the only guess left.
    let conversations = snapshot.conversations
    let hasProcessRecords = snapshot.hasProcessRecords
    var open: [String: [TerminalSession]] = [:]
    for workspace in Workspace.all {
        for (windowId, span) in workspace.stackingLayout.placements {
            guard let window = Window.get(byId: windowId), isSessionRestoreTerminal(window) else { continue }
            guard let cwd = snapshot.cwds[windowId] else { continue }
            lastKnownTerminalCwd[windowId] = cwd
            let saved = store.sessions(cwd: cwd)
            // The title tells the terminals in one cwd apart, so never
            // borrow a sibling's: fall back only to what was saved for
            // this same cell.
            let title = normalizedSessionTitle(snapshot.titles[windowId] ?? "")
                ?? saved.first(where: { $0.workspace == workspace.name && $0.span == span })?.title
            // Keep the id mur already has for this conversation (same
            // title) if it can't be told right now: a claude that just
            // started hasn't written its records yet, and dropping the id
            // would downgrade the next restore to the picker.
            var sessionId = conversations[windowId]
            if sessionId == nil, claude.contains(cwd) {
                sessionId = saved.first(where: { $0.title != nil && $0.title == title && $0.claudeSessionId != nil })?.claudeSessionId
                if sessionId == nil, !hasProcessRecords { sessionId = await claudeSessionId(forCwd: cwd) }
            }
            let kind: TerminalSession.Kind = sessionId != nil || (claude.contains(cwd) && !hasProcessRecords) ? .claude : .shell
            open[cwd, default: []].append(TerminalSession(
                cwd: cwd, kind: kind, workspace: workspace.name, span: span, claudeSessionId: sessionId, title: title,
            ))
        }
    }
    // Only the cwds that have a terminal open now are rewritten; a cwd whose
    // windows are all gone keeps its sessions (see the close handling below).
    if Task.isCancelled { return }
    for (cwd, sessions) in open {
        store.replace(cwd: cwd, with: keepingRelaunched(sessions, seen: Set(conversations.values), in: cwd))
    }
    store.save()
}

/// mur — conversations relaunched this run whose window hasn't shown them
/// yet, by session id. A cwd with one terminal open is rewritten with just
/// that terminal, so a relaunch that never got a window (the `-e claude`
/// that found no `claude`) was dropped from the store by the first sweep
/// after the restore, and the next restart had nothing left to bring back:
/// five conversations of one repo went that way.
@MainActor var relaunchedSessions: [String: TerminalSession] = [:]

/// `open` (the terminals open in `cwd`), plus every conversation mur
/// relaunched there that no window runs yet. One a window runs (`seen`) is
/// settled and no longer kept.
@MainActor
func keepingRelaunched(_ open: [TerminalSession], seen: Set<String>, in cwd: String) -> [TerminalSession] {
    for id in seen where relaunchedSessions.removeValue(forKey: id) != nil {
        spendRelaunchInput(sessionId: id)
    }
    let saved = Set(open.compactMap(\.claudeSessionId))
    return open + relaunchedSessions.values.filter { $0.cwd == cwd && !saved.contains($0.claudeSessionId ?? "") }
}

/// mur — the last cwd mur saw for each terminal window. A closed window's
/// `AXDocument` can't be read any more, so the mapping has to be kept while
/// the window is alive to know which session just went away.
@MainActor private var lastKnownTerminalCwd: [UInt32: String] = [:]

/// The last cwd mur saw for a terminal window, without asking it.
@MainActor func knownTerminalCwd(_ windowId: WindowId) -> String? { lastKnownTerminalCwd[windowId] }

/// mur — a terminal window closed: stop restoring its session. Without this
/// the store only ever grows, and a terminal the user deliberately closed
/// gets resurrected — with `claude --resume` — on every single restart.
///
/// Deliberately DELAYED. At logout / shutdown every window closes at once
/// while mur is still up; pruning immediately would wipe the very snapshot
/// the next boot is supposed to restore from. mur is normally gone long
/// before the delay elapses, so the file keeps its pre-shutdown state.
@MainActor
func forgetTerminalSessionOnWindowClose(_ windowId: UInt32) {
    guard let cwd = lastKnownTerminalCwd.removeValue(forKey: windowId) else { return }
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 20_000_000_000)
        // Another terminal may still be sitting in that directory (several
        // claude sessions in one repo is normal) — then the session lives on.
        if await openTerminalCwds().contains(cwd) { return }
        terminalSessionStore.forget(cwd: cwd)
        terminalSessionStore.save()
    }
}

/// On startup, relaunch each saved terminal session whose window is no
/// longer open, in its cwd (resuming claude if it was a claude session).
/// Gated by `experimental-session-restore`.
@MainActor
func relaunchMissingTerminalSessions() {
    guard config.experimentalSessionRestore else { return }
    Task { @MainActor in
        // mur — WAIT FOR THE WINDOW SET TO SETTLE FIRST. This runs off the
        // first coordinated restore, ~90ms after the first window registers,
        // when most terminals aren't in `MacWindow.allWindows` yet and the
        // ones that are haven't published `AXDocument` (the cwd) either. Ask
        // right then and every saved session looks "missing", so mur
        // relaunches sessions whose windows are open and running — the
        // "session restore triggers on every restart" symptom. Poll until
        // the observed cwd set stops growing, then decide.
        var openCwds = await openTerminalCwds()
        for _ in 0 ..< 12 { // ≤ 6s
            try? await Task.sleep(nanoseconds: 500_000_000)
            let again = await openTerminalCwds()
            let settled = again == openCwds && !again.isEmpty
            openCwds.formUnion(again)
            if settled { break }
        }
        // Fail safe: terminals ARE open but not one of them reported a cwd
        // (no shell integration, or AXDocument still empty). Relaunching
        // from here would duplicate every session — and a `claude` session
        // is expensive to duplicate — so skip this round entirely.
        let terminalsOpen = MacWindow.allWindows.contains {
            sessionRestoreTerminalBundleIds.contains($0.app.rawAppBundleId ?? "")
        }
        if openCwds.isEmpty && terminalsOpen { return }
        // mur — a live `claude` process in that directory is conclusive, and
        // unlike the window set it doesn't depend on timing: the settle poll
        // above can end while a slow window hasn't registered (or has no
        // cwd), and the session would be relaunched on top of the one that's
        // already running. Re-read both right before deciding.
        openCwds.formUnion(await openTerminalCwds())
        let openTitles = await openTerminalTitles()
        let running = await claudeCwds()
        unsafe fputs("mur session-restore: open=\(openCwds.sorted()) titles=\(openTitles.sorted()) claude=\(running.sorted()) saved=\(terminalSessionStore.all.map(\.cwd).sorted())\n", stderr)
        relaunch(sessions: terminalSessionStore.byCwd, openTitles: openTitles, openCwdCounts: await openTerminalCwdCounts())
    }
}

/// mur — relaunch EVERY saved terminal whose window is gone, not one per
/// cwd: two terminals in one repo, often rows of one column, came back as
/// one. A conversation with an id is its own session: relaunched unless it
/// runs (`~/.claude/sessions`) or a window shows its title. Without an id
/// (the picker), at most one per cwd, and none while a claude runs there:
/// they would all resolve to the same conversation. Shells: as many as the
/// cwd has fewer open terminals than saved ones.
@MainActor
private func relaunch(sessions byCwd: [String: [TerminalSession]], openTitles: Set<String>, openCwdCounts: [String: Int]) {
    let running = runningClaudeSessions()
    let runningIds = Set(running.map(\.sessionId))
    var started = Set<String>()
    for cwd in byCwd.keys.sorted() where FileManager.default.fileExists(atPath: cwd) {
        let sessions = byCwd[cwd] ?? []
        func spawn(_ session: TerminalSession) {
            unsafe fputs("mur session-restore: relaunching \(session.cwd) (\(session.kind)\(session.claudeSessionId.map { " " + $0 } ?? ""))\n", stderr)
            spawnTerminalSession(session)
        }
        let claudeRunsHere = running.contains { $0.cwd == cwd }
        var openHere = openCwdCounts[cwd] ?? 0
        for session in sessions where session.kind == .claude {
            if session.title.map(openTitles.contains) ?? false { openHere -= 1; continue }
            if let id = session.claudeSessionId {
                if runningIds.contains(id) { openHere -= 1; continue }
                if started.insert(id).inserted { spawn(session) }
            } else if !claudeRunsHere, openHere <= 0, started.insert("picker:" + cwd).inserted {
                spawn(session)
            }
        }
        let shells = sessions.filter { $0.kind == .shell && !($0.title.map(openTitles.contains) ?? false) }
        for session in shells.prefix(max(0, shells.count - max(0, openHere))) { spawn(session) }
    }
}

/// A window title reduced to what identifies the conversation: Claude Code
/// prefixes its title with a status glyph (✳ ◐ ⠂ …) that changes while it
/// works, so everything before the first letter or digit is dropped. `nil`
/// for an empty title or a bare shell prompt path, which identify nothing.
func normalizedSessionTitle(_ raw: String) -> String? {
    let t = String(raw.drop { !($0.isLetter || $0.isNumber) }).trimmingCharacters(in: .whitespaces)
    return t.isEmpty ? nil : t
}

/// Normalised titles of the terminal windows mur currently knows about.
@MainActor
private func openTerminalTitles() async -> Set<String> {
    var titles = Set<String>()
    for window in MacWindow.allWindows
        where sessionRestoreTerminalBundleIds.contains(window.app.rawAppBundleId ?? "")
    {
        if let t = normalizedSessionTitle((try? await window.title) ?? "") { titles.insert(t) }
    }
    return titles
}

/// How many open terminal windows sit in each cwd.
@MainActor
private func openTerminalCwdCounts() async -> [String: Int] {
    var counts: [String: Int] = [:]
    for window in MacWindow.allWindows where sessionRestoreTerminalBundleIds.contains(window.app.rawAppBundleId ?? "") {
        if let cwd = await resolveTerminalCwd(window) { counts[cwd, default: 0] += 1 }
    }
    return counts
}

/// Working directories of the terminal windows mur currently knows about.
@MainActor
private func openTerminalCwds() async -> Set<String> {
    var cwds = Set<String>()
    for window in MacWindow.allWindows {
        let appId = window.app.rawAppBundleId ?? ""
        guard sessionRestoreTerminalBundleIds.contains(appId) else { continue }
        if let cwd = await resolveTerminalCwd(window) { cwds.insert(cwd) }
    }
    return cwds
}

/// mur — cwd of a terminal mur has just relaunched, and when. Sessions
/// mur spawned before `terminalRelaunchArguments` typed claude into a shell
/// ran it DIRECTLY (no shell), so no shell integration ran and Ghostty
/// never published `AXDocument`; a window that reports no cwd still needs
/// this, and so does a shell that hasn't reached its prompt. Left at that, the session is never re-recorded, its
/// window never matches on the next start, and mur relaunches a duplicate
/// at every restart. Adopting the spawn's cwd for the window that shows up
/// right after closes the loop.
@MainActor private var pendingSpawnedCwds: [(cwd: String, at: Date)] = []

/// This window's cwd: what it reports, else what mur last saw, else the
/// session mur just spawned (see `pendingSpawnedCwds`).
///
/// Adoption is STICKY — the adopted cwd is written to `lastKnownTerminalCwd`
/// so every later question about this window answers the same way. Adoption
/// consumes a spawn record, and this is called from several places (the
/// settle poll, the coordinated restore, session capture); without the
/// sticky write the first caller ate the record and the next one adopted a
/// *different* session's cwd — restoring the window to the wrong workspace.
@MainActor
func resolveTerminalCwd(_ window: Window) async -> String? {
    if let cwd = try? await window.cwd, !cwd.isEmpty {
        lastKnownTerminalCwd[window.windowId] = cwd
        return cwd
    }
    if let known = lastKnownTerminalCwd[window.windowId] { return known }
    // A process mur relaunched for this window says where it was started.
    if let pid = (window as? MacWindow)?.macApp.pid,
       MacWindow.allWindows.count(where: { $0.macApp.pid == pid }) == 1,
       let cwd = windowSystem.processArguments(pid).flatMap(workingDirectoryArgument)
    {
        pendingSpawnedCwds.removeAll { $0.cwd == cwd }
        lastKnownTerminalCwd[window.windowId] = cwd
        return cwd
    }
    let cutoff = Date.now.addingTimeInterval(-120)
    pendingSpawnedCwds.removeAll { $0.at < cutoff }
    guard !pendingSpawnedCwds.isEmpty else { return nil }
    let adopted = pendingSpawnedCwds.removeFirst().cwd
    lastKnownTerminalCwd[window.windowId] = adopted
    return adopted
}

@MainActor
private func spawnTerminalSession(_ session: TerminalSession) {
    pendingSpawnedCwds.append((cwd: session.cwd, at: .now))
    if let id = session.claudeSessionId { relaunchedSessions[id] = session }
    var inputFile: URL? = nil
    if let command = terminalRelaunchCommand(session) {
        pruneRelaunchInputs(referenced: ghosttyArguments())
        let url = relaunchInputFile(sessionId: session.claudeSessionId)
        do {
            try writePrivately(command, to: url)
            inputFile = url
            Task { @MainActor in
                try? await Task.sleep(for: relaunchInputSpan)
                spendRelaunchInput(url)
            }
        } catch {
            unsafe fputs("mur session-restore: can't write \(url.path) (\(error)), the command goes inline\n", stderr)
        }
    }
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/open")
    process.arguments = ["-na", sessionRestoreGhosttyAppPath, "--args"] + terminalRelaunchArguments(session, inputFile: inputFile)
    _ = try? process.run()
}

/// Where Claude Code keeps its per-directory transcripts.
let claudeProjectsDir: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/projects", isDirectory: true)

/// mur — the resumable Claude Code conversation running in `cwd`, as its
/// transcript id (ported from naru's `session/claude.rs`).
///
/// Claude Code persists each conversation to
/// `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`, where the encoding
/// replaces every non-alphanumeric character with `-`. The newest transcript
/// is the live conversation. The encoding is LOSSY — `/a/b` and `/a.b` both
/// encode to `-a-b` — so a candidate is confirmed against the `cwd` recorded
/// inside the transcript before its id is trusted.
///
/// Worth the trouble because a bare `claude --resume` opens the interactive
/// session PICKER: without the id, every restored terminal comes back
/// sitting at a chooser instead of in the conversation it was in.
func claudeSessionId(forCwd cwd: String, projectsDir: URL = claudeProjectsDir) async -> String? {
    await Task.detached { () -> String? in
        let encoded = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        let dir = projectsDir.appendingPathComponent(encoded, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
        ) else { return nil }
        let transcripts = files
            .filter { $0.pathExtension == "jsonl" }
            .compactMap { url -> (Date, URL)? in
                guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate else { return nil }
                return (date, url)
            }
            .sorted { $0.0 > $1.0 } // newest first — the live conversation
        for (_, url) in transcripts where transcriptCwd(url) == cwd {
            return url.deletingPathExtension().lastPathComponent
        }
        return nil
    }.value
}

/// The working directory a transcript was recorded in, from the `cwd` field
/// of its JSONL records. The leading records are session metadata that carry
/// no `cwd`, so a bounded prefix is scanned.
private func transcriptCwd(_ url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    // The cwd-carrying record shows up within the first handful of lines
    // (line 5 in practice), but a single record can be large, and a
    // transcript runs to megabytes — so read a bounded head, not the file.
    guard let head = try? handle.read(upToCount: 1_048_576) else { return nil }
    for line in String(decoding: head, as: UTF8.self).split(separator: "\n").prefix(64) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cwd = obj["cwd"] as? String else { continue }
        return cwd
    }
    return nil
}

/// Set of working directories that currently have a `claude` process, read
/// off the main thread. Used to tag a captured session as `.claude`.
private func claudeCwds() async -> Set<String> {
    await Task.detached { claudeCwdsNow() }.value
}

/// `claudeCwds` on the caller's thread: runs `pgrep`, then `lsof` per process.
func claudeCwdsNow() -> Set<String> {
    let script = "for p in $(/usr/bin/pgrep -f '[c]laude' 2>/dev/null); do "
        + "/usr/sbin/lsof -a -p \"$p\" -d cwd -Fn 2>/dev/null | /usr/bin/sed -n 's/^n//p'; done | /usr/bin/sort -u"
    let process = Process()
    process.executableURL = URL(filePath: "/bin/bash")
    process.arguments = ["-c", script]
    let pipe = Pipe()
    process.standardOutput = pipe
    guard (try? process.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return Set(String(decoding: data, as: UTF8.self)
        .split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty })
}
