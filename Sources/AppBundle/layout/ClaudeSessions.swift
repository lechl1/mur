import AppKit
import Common
import Darwin
import Foundation

/// mur — WHICH CLAUDE CONVERSATION EACH TERMINAL WINDOW RUNS.
///
/// Several terminals in one repo is normal, and often as rows of one column.
/// The cwd can't tell them apart, and `claudeSessionId(forCwd:)` (the
/// newest transcript of the directory) gave every one of them the same id,
/// so a restart resumed one conversation in each and relaunched only one of
/// them. Claude Code records each running process in
/// `~/.claude/sessions/<pid>.json` (pid, session id, cwd), and its window
/// is titled with the conversation's title (the transcript's last
/// `ai-title` / `custom-title` record), so a window is tied to its
/// conversation by:
/// 1. the `--resume <id>` mur relaunched its Ghostty process with, when
///    that process has only this window and the conversation runs;
/// 2. its title, against the titles of the conversations running in its cwd;
/// 3. what is left: one window and one conversation left in a cwd go together.

/// A running Claude Code process, from `~/.claude/sessions/<pid>.json`.
struct RunningClaudeSession: Equatable {
    let pid: Int32
    let sessionId: String
    let cwd: String
}

/// A terminal window, as `attributeClaudeSessions` needs it.
struct TerminalWindowFacts {
    let windowId: WindowId
    let cwd: String
    /// Normalised (`normalizedSessionTitle`).
    let title: String?
    /// The id its process was started with (`--resume <id>`), if it is that
    /// process's only window.
    let resumedSessionId: String?
}

let claudeSessionsDir: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/sessions", isDirectory: true)

/// The Claude Code processes running now. A file whose process has exited
/// (Claude Code doesn't always remove it) is skipped.
func runningClaudeSessions(
    dir: URL = claudeSessionsDir,
    isAlive: (Int32) -> Bool = processIsAlive,
) -> [RunningClaudeSession] {
    guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
    return files.filter { $0.pathExtension == "json" }.compactMap { url in
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (obj["pid"] as? NSNumber)?.int32Value,
              let sessionId = obj["sessionId"] as? String,
              let cwd = obj["cwd"] as? String,
              isAlive(pid) else { return nil }
        return RunningClaudeSession(pid: pid, sessionId: sessionId, cwd: cwd)
    }.sorted { $0.pid < $1.pid }
}

func processIsAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

/// The title Claude Code shows for a conversation: the last `ai-title` or
/// `custom-title` record of its transcript. Titles are rewritten as the
/// conversation goes, so the TAIL is read; a transcript runs to megabytes.
func claudeSessionTitle(sessionId: String, cwd: String, projectsDir: URL = claudeProjectsDir) -> String? {
    let encoded = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    let url = projectsDir.appendingPathComponent(encoded, isDirectory: true).appendingPathComponent("\(sessionId).jsonl")
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    let tail: UInt64 = 2_097_152
    guard let size = try? handle.seekToEnd() else { return nil }
    try? handle.seek(toOffset: size > tail ? size - tail : 0)
    guard let data = try? handle.readToEnd() else { return nil }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
        where line.contains("\"ai-title\"") || line.contains("\"custom-title\"")
    {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        if let t = (obj["customTitle"] as? String) ?? (obj["aiTitle"] as? String) {
            return normalizedSessionTitle(t)
        }
    }
    return nil
}

/// A process's argv (`KERN_PROCARGS2`), or nil when it can't be read.
func processArguments(_ pid: pid_t) -> [String]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard unsafe sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard unsafe sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
    let argc = unsafe Int(buffer.withUnsafeBytes { unsafe $0.load(as: Int32.self) })
    // argc, the executable path, NUL padding, then argv[0..<argc].
    let parts = buffer[MemoryLayout<Int32>.size ..< size].split(separator: 0, omittingEmptySubsequences: true)
    guard parts.count > argc else { return nil }
    return parts.dropFirst().prefix(argc).map { String(decoding: $0, as: UTF8.self) }
}

/// The session id after `--resume` in `argv` (how mur relaunches one).
func resumedSessionId(argv: [String]) -> String? {
    guard let i = argv.firstIndex(of: "--resume"), argv.indices.contains(i + 1),
          !argv[i + 1].hasPrefix("-") else { return nil }
    return argv[i + 1]
}

/// The directory in a `--working-directory=<dir>` argument.
func workingDirectoryArgument(argv: [String]) -> String? {
    let prefix = "--working-directory="
    return argv.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
}

/// Window → conversation, in the order the type comment gives. Each
/// conversation goes to one window at most.
func attributeClaudeSessions(
    windows: [TerminalWindowFacts],
    running: [RunningClaudeSession],
    titleOf: (RunningClaudeSession) -> String?,
) -> [WindowId: String] {
    var out: [WindowId: String] = [:]
    var free = running
    func take(_ w: TerminalWindowFacts, _ i: Int) {
        out[w.windowId] = free[i].sessionId
        free.remove(at: i)
    }
    for w in windows {
        if let id = w.resumedSessionId, let i = free.firstIndex(where: { $0.sessionId == id }) { take(w, i) }
    }
    var titles: [String: String?] = [:]
    for w in windows where out[w.windowId] == nil {
        guard let title = w.title else { continue }
        if let i = free.firstIndex(where: { s in
            s.cwd == w.cwd && (titles[s.sessionId] ?? { let t = titleOf(s); titles[s.sessionId] = t; return t }()) == title
        }) { take(w, i) }
    }
    for cwd in Set(windows.map(\.cwd)) {
        let left = windows.filter { $0.cwd == cwd && out[$0.windowId] == nil }
        let leftSessions = free.indices.filter { free[$0].cwd == cwd }
        if left.count == 1, leftSessions.count == 1 { take(left[0], leftSessions[0]) }
    }
    return out
}

/// The Ghostty process's `--resume` id for `window`, if mur started that
/// process for it (it holds no other window).
@MainActor
func resumedSessionId(of window: Window) -> String? {
    guard let pid = (window as? MacWindow)?.macApp.pid,
          MacWindow.allWindows.count(where: { $0.macApp.pid == pid }) == 1,
          let argv = processArguments(pid) else { return nil }
    return resumedSessionId(argv: argv)
}

/// The conversation each terminal window in `windows` runs (see the top).
@MainActor
func claudeSessionsOfTerminals(_ windows: [Window]) async -> [WindowId: String] {
    var facts: [TerminalWindowFacts] = []
    for window in windows where sessionRestoreTerminalBundleIds.contains(window.app.rawAppBundleId ?? "") {
        guard let cwd = await resolveTerminalCwd(window) else { continue }
        facts.append(TerminalWindowFacts(
            windowId: window.windowId, cwd: cwd,
            title: normalizedSessionTitle((try? await window.title) ?? ""),
            resumedSessionId: resumedSessionId(of: window),
        ))
    }
    guard !facts.isEmpty else { return [:] }
    let input = facts
    return await Task.detached {
        attributeClaudeSessions(windows: input, running: runningClaudeSessions()) {
            claudeSessionTitle(sessionId: $0.sessionId, cwd: $0.cwd)
        }
    }.value
}
