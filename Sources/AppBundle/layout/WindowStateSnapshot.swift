import AppKit
import Common

/// How long one app gets to answer a save sweep's reads (the titles of its
/// windows and, for a terminal, their cwds) before the sweep goes on
/// without it. The apps are asked at the same time, so a sweep waits this
/// long at most, however many apps hang.
let saveSweepAppDeadline: UInt64 = 1_000_000_000

/// How long the sweep's Claude scan (the `~/.claude/sessions` records, the
/// transcripts' titles, `pgrep`/`lsof`) may take. Past it the sweep saves
/// no terminal sessions or arrangement this time, rather than saving them
/// without their conversations.
let saveSweepClaudeDeadline: UInt64 = 3_000_000_000

/// mur — what one save sweep (`persistWindowStateNow`) knows about the
/// windows it saves, read ONCE per sweep and shared by the window memory,
/// the arrangement and the terminal sessions. Each of them used to read
/// every title again (3-4 AX reads per window per sweep), every terminal's
/// cwd 3 times, and the Claude scan ran twice, all without a deadline: a
/// hung app held the sweep, and quitting, which waits for the sweep before
/// it brings the hidden windows back, stalled with it.
struct WindowStateSnapshot {
    /// Each window's title: read this sweep, else the last one mur read
    /// (`lastKnownWindowTitles`). A window in neither (its app didn't
    /// answer and mur never read its title) is missing, and is left out of
    /// the save: a blank title must never be saved as its identity.
    var titles: [WindowId: String] = [:]
    /// Each window floated on purpose's frame, unless it is hidden.
    var frames: [WindowId: Rect] = [:]
    /// Each terminal's cwd (`resolveTerminalCwd`), else the last known one.
    var cwds: [WindowId: String] = [:]
    /// Each terminal's Claude conversation (`attributeClaudeSessions`).
    var conversations: [WindowId: String] = [:]
    /// The directories a `claude` process runs in; nil when the Claude scan
    /// missed `saveSweepClaudeDeadline`.
    var claudeCwds: Set<String>? = []
    /// Whether Claude Code keeps per-process records (an older one doesn't).
    var hasProcessRecords = false
}

/// What the reads of one sweep brought back. A class so a read finishing
/// after its app's deadline writes here harmlessly: the snapshot was taken.
@MainActor
private final class SnapshotReads {
    /// "" for a read that failed (`MacWindow.title` answers "" on an AX error).
    var titles: [WindowId: String] = [:]
    var cwds: [WindowId: String] = [:]
    var frames: [WindowId: Rect] = [:]
}

@MainActor
func isSessionRestoreTerminal(_ window: Window) -> Bool {
    sessionRestoreTerminalBundleIds.contains(window.app.rawAppBundleId ?? "")
}

/// Read `windows` once, each app bounded by `deadline`, all apps at once.
/// An app that missed the refresh's deadline lately (`isUnresponsiveApp`)
/// isn't asked at all.
@MainActor
func takeWindowStateSnapshot(
    _ windows: [Window],
    deadline: UInt64 = saveSweepAppDeadline,
    claudeDeadline: UInt64 = saveSweepClaudeDeadline,
) async -> WindowStateSnapshot {
    let reads = SnapshotReads()
    let byApp = Dictionary(grouping: windows) { $0.app.pid }
    let tasks = byApp.filter { !isUnresponsiveApp($0.key) }.values.map { appWindows in
        Task { @MainActor in
            _ = try? await withAxDeadline(nanoseconds: deadline) { () async in
                for window in appWindows {
                    reads.titles[window.windowId] = (try? await window.title) ?? ""
                    // A floating window's spot (`captureFloatingWindows`); a
                    // hidden one's is the one it had before it was parked.
                    if explicitlyFloatingWindowIds.contains(window.windowId), !window.isHiddenInCorner,
                       let rect = try? await window.getAxRect()
                    {
                        reads.frames[window.windowId] = rect
                    }
                    if isSessionRestoreTerminal(window), let cwd = await resolveTerminalCwd(window) {
                        reads.cwds[window.windowId] = cwd
                    }
                }
            }
        }
    }
    for task in tasks { await task.value }

    var snapshot = WindowStateSnapshot()
    for window in windows {
        let id = window.windowId
        let read = reads.titles[id]
        if let read, !read.isEmpty {
            snapshot.titles[id] = read
            // Not for a window that closed during the read: its entry is gone.
            if Window.get(byId: id) != nil { lastKnownWindowTitles[id] = read }
        } else if let known = lastKnownWindowTitles[id] {
            snapshot.titles[id] = known
        } else if read != nil {
            snapshot.titles[id] = "" // answered, and has no title
        }
        if isSessionRestoreTerminal(window), let cwd = reads.cwds[id] ?? knownTerminalCwd(id) {
            snapshot.cwds[id] = cwd
        }
        if let frame = reads.frames[id] { snapshot.frames[id] = frame }
    }

    let facts = windows.compactMap { window -> TerminalWindowFacts? in
        guard let cwd = snapshot.cwds[window.windowId] else { return nil }
        return TerminalWindowFacts(
            windowId: window.windowId, cwd: cwd,
            title: snapshot.titles[window.windowId].flatMap(normalizedSessionTitle),
            resumedSessionId: resumedSessionId(of: window),
        )
    }
    guard !facts.isEmpty else { return snapshot } // no terminal: no scan
    let scan = try? await withAxDeadline(nanoseconds: claudeDeadline) { () async -> ClaudeScan in
        await Task.detached { scanClaude(facts) }.value
    }
    snapshot.conversations = scan?.conversations ?? [:]
    snapshot.claudeCwds = scan?.cwds
    snapshot.hasProcessRecords = scan?.hasProcessRecords ?? false
    return snapshot
}

/// The sweep's one Claude scan.
private struct ClaudeScan: Sendable {
    let conversations: [WindowId: String]
    let cwds: Set<String>
    let hasProcessRecords: Bool
}

private func scanClaude(_ facts: [TerminalWindowFacts]) -> ClaudeScan {
    let running = runningClaudeSessions()
    return ClaudeScan(
        conversations: attributeClaudeSessions(windows: facts, running: running) {
            claudeSessionTitle(sessionId: $0.sessionId, cwd: $0.cwd)
        },
        cwds: claudeCwdsNow(),
        hasProcessRecords: !running.isEmpty,
    )
}

/// mur — what the last sweep read, for the layout saves between sweeps
/// (`persistLayoutNow`). The Claude half is from the last sweep whose scan
/// finished: one that missed its deadline knows no conversation.
@MainActor private var lastSweepTitles: [WindowId: String] = [:]
@MainActor private var lastClaudeScan: (conversations: [WindowId: String], cwds: Set<String>, hasProcessRecords: Bool)? = nil

@MainActor
func rememberSweep(_ snapshot: WindowStateSnapshot) {
    lastSweepTitles = snapshot.titles
    if let cwds = snapshot.claudeCwds {
        lastClaudeScan = (snapshot.conversations, cwds, snapshot.hasProcessRecords)
    }
}

/// The tests' sweeps are their own.
@MainActor
func forgetLastSweep() {
    lastSweepTitles = [:]
    lastClaudeScan = nil
}

/// `windows` as the last sweep saw them, without asking any app: each
/// title the last one read (`lastKnownWindowTitles`, else the sweep's, ""
/// included), each terminal's last known cwd, the last Claude scan's
/// conversations. nil before any sweep's Claude scan finished. A window
/// neither knows a title of is left out, as a sweep leaves it out.
@MainActor
func cachedWindowStateSnapshot(_ windows: [Window]) -> WindowStateSnapshot? {
    guard let scan = lastClaudeScan else { return nil }
    var snapshot = WindowStateSnapshot()
    for window in windows {
        let id = window.windowId
        if let title = lastKnownWindowTitles[id] ?? lastSweepTitles[id] { snapshot.titles[id] = title }
        if isSessionRestoreTerminal(window), let cwd = knownTerminalCwd(id) { snapshot.cwds[id] = cwd }
    }
    snapshot.conversations = scan.conversations
    snapshot.claudeCwds = scan.cwds
    snapshot.hasProcessRecords = scan.hasProcessRecords
    return snapshot
}
