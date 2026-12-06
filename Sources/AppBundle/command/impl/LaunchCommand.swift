import AppKit
import Common
import Foundation

/// `mur launch -- <program> [<arg>...]` — start a program; the window its
/// app opens next goes on the workspace the user is on (`PendingLaunches`).
struct LaunchCommand: Command {
    let args: LaunchCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async throws -> BinaryExitCode {
        let command = args.command
        guard !command.isEmpty else {
            io.err("launch: nothing to run; usage: launch -- <program> [<arg>...]")
            return .fail
        }
        guard let appId = args.app ?? launchedAppId(command, bundleId: appBundleId) else {
            io.err("launch: can't tell which app `\(command.joined(separator: " "))` opens a window of; pass --app <bundle-id>")
            return .fail
        }
        let workspace: Workspace = args.workspaceName.map { Workspace.get(byName: $0.raw) } ?? focus.workspace
        pendingLaunches.expect(appId: appId, workspace: workspace.name, now: .now)
        let launch = pendingLaunches.launches.last
        do {
            try startProgram(command, in: args.cwd)
        } catch {
            if let launch { pendingLaunches.cancel(launch) }
            io.err("launch: can't run \(command[0]): \(error)")
            return .fail
        }
        eprint("mur: \(Date.now.formatted(.iso8601)) launch: \(appId) on \(workspace.name): \(command.joined(separator: " "))")
        return .succ
    }
}

/// Start `command` in `directory`, not waited for. A bare program name is
/// looked up on `PATH`, with the usual install directories added: mur
/// started at login has launchd's.
@MainActor
private func startProgram(_ command: [String], in directory: String?) throws {
    let process = Process()
    var env = ProcessInfo.processInfo.environment
    let path = [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin", "/usr/local/bin", "/opt/homebrew/bin", "\(NSHomeDirectory())/.local/bin"]
        .joined(separator: ":")
    env["PATH"] = path
    process.environment = env
    process.executableURL = URL(filePath: try executablePath(command[0], path: path))
    process.arguments = Array(command.dropFirst())
    if let directory { process.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory) }
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
}

private struct ProgramNotFound: Error, CustomStringConvertible {
    let name: String
    var description: String { "\(name) is not on PATH" }
}

private func executablePath(_ program: String, path: String) throws -> String {
    if program.contains("/") { return program }
    let found = path.split(separator: ":").lazy
        .map { ($0 as NSString).appendingPathComponent(program) }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    guard let found else { throw ProgramNotFound(name: program) }
    return found
}
