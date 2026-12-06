import Foundation

/// mur — the command a restored claude terminal types, handed to Ghostty
/// ONCE (`--input=path:<file>`), not as `--input=<command>`.
///
/// A restored terminal is a Ghostty instance of its own (`open -na`), and
/// its arguments are that instance's configuration: every window, tab and
/// split opened in it later (⌘N) typed `claude --resume <id>` again and
/// resumed the same conversation, where the user expects a shell in the
/// same directory. So the command goes in a file, and once the
/// conversation runs (or `relaunchInputSpan` has passed) the file is
/// emptied: a later surface reads it, sends nothing, and is a plain shell
/// (`--working-directory` still puts it in the directory).
///
/// Emptied, never deleted: a missing `input` path makes Ghostty refuse the
/// surface ("A configured `input` path was not found … Ghostty can't
/// continue"), and an empty file starts the shell as usual (Ghostty 1.4,
/// both checked live). A file is deleted only once no Ghostty instance's
/// arguments name it (`pruneRelaunchInputs`).
///
/// The file of a conversation is named after its id
/// (`resume-<id>.input`), so the Ghostty process's arguments still tie
/// its window to the conversation (`resumedSessionId(argv:)`).

/// Where the files live: private, they hold session ids.
let relaunchInputDirectory: URL = murStateDirectory.appendingPathComponent("relaunch", isDirectory: true)

/// The longest a file keeps its command when mur never sees the
/// conversation run (the picker, a claude that failed to start).
let relaunchInputSpan: Duration = .seconds(120)

private let resumePrefix = "resume-"
private let inputSuffix = ".input"

/// The file to hand Ghostty for `sessionId`, or for the picker (`nil`). An
/// id that isn't a plain token (Claude's are UUIDs) gets an anonymous name.
func relaunchInputFile(sessionId: String?, in dir: URL = relaunchInputDirectory) -> URL {
    let safe = sessionId.flatMap { id in
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } ? id : nil
    }
    let name = safe.map { resumePrefix + $0 } ?? "picker-" + UUID().uuidString
    return dir.appendingPathComponent(name + inputSuffix)
}

/// The session id a `resume-<id>.input` path names.
func sessionId(ofRelaunchInput path: String) -> String? {
    let name = (path as NSString).lastPathComponent
    guard name.hasPrefix(resumePrefix), name.hasSuffix(inputSuffix) else { return nil }
    let id = name.dropFirst(resumePrefix.count).dropLast(inputSuffix.count)
    return id.isEmpty ? nil : String(id)
}

/// Empty `url` if it exists: the surfaces opened from now on type nothing.
func spendRelaunchInput(_ url: URL) {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try? writePrivately(Data(), to: url)
}

/// The conversation `sessionId` runs: its file has done its job.
func spendRelaunchInput(sessionId: String, in dir: URL = relaunchInputDirectory) {
    spendRelaunchInput(relaunchInputFile(sessionId: sessionId, in: dir))
}

/// Delete the spent files no running Ghostty names (`referenced`: every
/// argument of every Ghostty process). A file still holding its command
/// is left for its timer.
func pruneRelaunchInputs(referenced: Set<String>, in dir: URL = relaunchInputDirectory) {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
    for name in names where name.hasSuffix(inputSuffix) {
        let url = dir.appendingPathComponent(name)
        let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int
        guard size == 0, !referenced.contains("--input=path:" + url.path) else { continue }
        try? fm.removeItem(at: url)
    }
}

/// Every argument of every running Ghostty instance mur knows.
@MainActor
func ghosttyArguments() -> Set<String> {
    var out = Set<String>()
    for (pid, app) in MacApp.allAppsMap where sessionRestoreTerminalBundleIds.contains(app.rawAppBundleId ?? "") {
        out.formUnion(windowSystem.processArguments(pid) ?? [])
    }
    return out
}
