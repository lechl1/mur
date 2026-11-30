@testable import AppBundle
import Common
import Foundation
import Testing

/// mur — resolving the Claude Code conversation running in a directory, so a
/// restored terminal comes back in it rather than at the session picker.
@Suite("ClaudeSession")
struct ClaudeSessionTest {
    private func makeProjects() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mur-claude-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// Write `<projects>/<encoded>/<id>.jsonl` recording `cwd`, with `mtime`.
    private func writeTranscript(
        in projects: URL, encoded: String, id: String, cwd: String, mtime: Date,
    ) {
        let dir = projects.appendingPathComponent(encoded, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id).jsonl")
        // Leading metadata records carry no cwd — the scan has to look past them.
        let body = """
            {"type":"mode","mode":"default"}
            {"type":"user","cwd":"\(cwd)","message":"hi"}
            """
        try? body.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    @Test func resolvesNewestTranscriptForTheDirectory() async {
        let projects = makeProjects()
        defer { try? FileManager.default.removeItem(at: projects) }
        let cwd = "/Users/x/src/mur"
        let encoded = "-Users-x-src-mur"
        writeTranscript(in: projects, encoded: encoded, id: "old", cwd: cwd, mtime: .now - 600)
        writeTranscript(in: projects, encoded: encoded, id: "live", cwd: cwd, mtime: .now)

        #expect(await claudeSessionId(forCwd: cwd, projectsDir: projects) == "live")
        // Nothing recorded for a directory mur has never seen.
        #expect(await claudeSessionId(forCwd: "/Users/x/other", projectsDir: projects) == nil)
    }

    /// The directory encoding is lossy: `/Users/x/a.b` and `/Users/x/a/b` both
    /// encode to `-Users-x-a-b`, so their transcripts share one directory. The
    /// cwd recorded INSIDE the transcript is what disambiguates them.
    @Test func lossyEncodingIsDisambiguatedByRecordedCwd() async {
        let projects = makeProjects()
        defer { try? FileManager.default.removeItem(at: projects) }
        let encoded = "-Users-x-a-b"
        writeTranscript(in: projects, encoded: encoded, id: "dotted", cwd: "/Users/x/a.b", mtime: .now)
        writeTranscript(in: projects, encoded: encoded, id: "nested", cwd: "/Users/x/a/b", mtime: .now - 60)

        // The newest transcript belongs to the OTHER directory, so the older
        // one wins for this cwd instead of the newest overall.
        #expect(await claudeSessionId(forCwd: "/Users/x/a/b", projectsDir: projects) == "nested")
        #expect(await claudeSessionId(forCwd: "/Users/x/a.b", projectsDir: projects) == "dotted")
    }
}

/// mur — tying each terminal window to its own conversation, so terminals in
/// one repo don't all save (and resume) the newest one.
@Suite("ClaudeSessionAttribution")
struct ClaudeSessionAttributionTest {
    private func window(_ id: WindowId, _ cwd: String, _ title: String?, resumed: String? = nil) -> TerminalWindowFacts {
        TerminalWindowFacts(windowId: id, cwd: cwd, title: title, resumedSessionId: resumed)
    }

    @Test func eachWindowGetsTheConversationWithItsTitle() {
        let running = [
            RunningClaudeSession(pid: 1, sessionId: "a", cwd: "/r"),
            RunningClaudeSession(pid: 2, sessionId: "b", cwd: "/r"),
        ]
        let titles = ["a": "Card overlay", "b": "Shared status line"]
        let out = attributeClaudeSessions(
            windows: [window(10, "/r", "Shared status line"), window(11, "/r", "Card overlay")],
            running: running,
        ) { titles[$0.sessionId] }
        #expect(out == [10: "b", 11: "a"])
    }

    @Test func aRelaunchedWindowIsKnownByItsResumeArgument() {
        let running = [
            RunningClaudeSession(pid: 1, sessionId: "a", cwd: "/r"),
            RunningClaudeSession(pid: 2, sessionId: "b", cwd: "/r"),
        ]
        // Both still say "Claude Code": the titles tell nothing yet.
        let out = attributeClaudeSessions(
            windows: [window(10, "/r", "Claude Code", resumed: "b"), window(11, "/r", "Claude Code", resumed: "a")],
            running: running,
        ) { _ in nil }
        #expect(out == [10: "b", 11: "a"])
    }

    @Test func theLastWindowAndConversationOfACwdGoTogether() {
        let running = [
            RunningClaudeSession(pid: 1, sessionId: "a", cwd: "/r"),
            RunningClaudeSession(pid: 2, sessionId: "b", cwd: "/r"),
            RunningClaudeSession(pid: 3, sessionId: "c", cwd: "/s"),
            RunningClaudeSession(pid: 4, sessionId: "d", cwd: "/s"),
        ]
        let out = attributeClaudeSessions(
            windows: [window(10, "/r", "Card overlay"), window(11, "/r", "Claude Code"), window(12, "/s", "?")],
            running: running,
        ) { $0.sessionId == "a" ? "Card overlay" : nil }
        // /r: 10 by title, 11 is what's left. /s: two conversations, one
        // window, so no guess.
        #expect(out == [10: "a", 11: "b"])
    }

    @Test func readsTheRunningProcessesAndSkipsExitedOnes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mur-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #"{"pid":5,"sessionId":"live","cwd":"/r","kind":"interactive"}"#.write(to: dir.appendingPathComponent("5.json"), atomically: true, encoding: .utf8)
        try #"{"pid":6,"sessionId":"gone","cwd":"/r"}"#.write(to: dir.appendingPathComponent("6.json"), atomically: true, encoding: .utf8)
        #expect(runningClaudeSessions(dir: dir) { $0 == 5 } == [RunningClaudeSession(pid: 5, sessionId: "live", cwd: "/r")])
    }

    @Test func theTitleIsTheTranscriptsLastOne() throws {
        let projects = FileManager.default.temporaryDirectory.appendingPathComponent("mur-titles-\(UUID().uuidString)")
        let dir = projects.appendingPathComponent("-r", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projects) }
        let body = """
            {"type":"ai-title","aiTitle":"First idea","sessionId":"x"}
            {"type":"user","cwd":"/r"}
            {"type":"ai-title","aiTitle":"Card overlay","sessionId":"x"}
            {"type":"assistant"}
            """
        try body.write(to: dir.appendingPathComponent("x.jsonl"), atomically: true, encoding: .utf8)
        #expect(claudeSessionTitle(sessionId: "x", cwd: "/r", projectsDir: projects) == "Card overlay")
    }

    @Test func relaunchArgumentsAreRead() {
        let argv = ["/Applications/Ghostty.app/Contents/MacOS/ghostty", "--working-directory=/r", "-e", "claude", "--resume", "abc"]
        #expect(resumedSessionId(argv: argv) == "abc")
        #expect(workingDirectoryArgument(argv: argv) == "/r")
        #expect(resumedSessionId(argv: ["claude", "--resume"]) == nil)
        // This very process has an argv to read.
        #expect(processArguments(getpid())?.isEmpty == false)
    }
}
