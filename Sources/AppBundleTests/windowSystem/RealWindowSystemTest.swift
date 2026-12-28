@testable import AppBundle
import AppKit
import Foundation
import os
import Testing

/// mur — the real-OS suite: the scenarios of `FakeWindowSystemTest`, run
/// against macOS through `RealWindowSystem`. Where the fake and the real
/// system part ways, one of these fails.
///
/// It runs only when asked (`MUR_REAL_SUITE=1`, which `swift-test.sh` sets
/// after the fake suite passed) on a compatible machine: a GUI session whose
/// test process is trusted for Accessibility. Anywhere else it is skipped,
/// saying why. It never reads or writes a window of the user's: every
/// window it touches belongs to a `MurTestWindows` process it starts, and
/// stops, itself.
@Suite("window system: real", .serialized, .disabled(if: RealMachine.skipReason != nil, Comment(rawValue: RealMachine.skipReason ?? "")))
struct RealWindowSystemTest {
    @Test func aWindowIsDescribedAlike() async throws {
        try await withRealHost { try await WindowSystemScenarios.aWindowIsDescribedAlike($0) }
    }

    @Test func aWriteIsEchoedOncePerChange() async throws {
        try await withRealHost { try await WindowSystemScenarios.aWriteIsEchoedOncePerChange($0) }
    }

    @Test func aMinimumSizeWins() async throws {
        try await withRealHost { try await WindowSystemScenarios.aMinimumSizeWins($0) }
    }

    @Test func anAppSnapsToItsSteps() async throws {
        try await withRealHost { try await WindowSystemScenarios.anAppSnapsToItsSteps($0) }
    }

    @Test func anAnimationFrameIsOneWriteOfEach() async throws {
        try await withRealHost { try await WindowSystemScenarios.anAnimationFrameIsOneWriteOfEach($0) }
    }

    @Test func aCloseIsSeenOnTheAppElement() async throws {
        try await withRealHost { try await WindowSystemScenarios.aCloseIsSeenOnTheAppElement($0) }
    }

    @Test func aHungAppKeepsItsWindowsButDoesNotAnswer() async throws {
        try await withRealHost { try await WindowSystemScenarios.aHungAppKeepsItsWindowsButDoesNotAnswer($0) }
    }

    @Test func aWindowOfOneWidthIsFoundByTheProbe() async throws {
        try await withRealHost { try await WindowSystemScenarios.aWindowOfOneWidthIsFoundByTheProbe($0) }
    }

    @Test func anAppIsDescribedAndItsQuitIsSeen() async throws {
        try await withRealHost { try await WindowSystemScenarios.anAppIsDescribedAndItsQuitIsSeen($0) }
    }

    /// The process table: the fake answers these from its own table.
    @Test func theKernelKnowsThisProcess() {
        let system = RealWindowSystem()
        #expect(system.parentPid(of: getpid()) == getppid())
        #expect(system.processArguments(getpid())?.isEmpty == false)
    }

    private func withRealHost(_ body: (RealScenarioHost) async throws -> Void) async throws {
        let host = RealScenarioHost()
        defer { host.tearDown() }
        try await body(host)
    }
}

/// Whether this machine can run the real suite, and if not, why.
enum RealMachine {
    static let skipReason: String? = {
        guard ProcessInfo.processInfo.environment["MUR_REAL_SUITE"] == "1" else {
            return "the real-OS suite runs only when asked: MUR_REAL_SUITE=1 (swift-test.sh, after the fake suite)"
        }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true
        else { return "no GUI session on the console" }
        // Locked, the window server draws no new window and Accessibility
        // waits on it: every scenario failed (13 issues), and the user's
        // mur was waiting for the unlock too.
        guard (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue != true else {
            return "the screen is locked"
        }
        guard AXIsProcessTrusted() else {
            return "this test process isn't trusted for Accessibility (System Settings → Privacy & Security → Accessibility, for the terminal running the tests)"
        }
        guard FileManager.default.isExecutableFile(atPath: RealScenarioHost.helper.path) else {
            return "MurTestWindows isn't built next to the tests (\(RealScenarioHost.helper.path))"
        }
        return nil
    }()
}

/// Windows of `MurTestWindows` processes this host starts, and only those.
///
/// The helper runs from an app bundle made for it whose Info.plist says
/// `LSBackgroundOnly`: from its first instant an app that can't activate,
/// which a mur running on the machine never registers. A bare executable
/// starts as a regular app, and an accessory one could still activate as it
/// started: either way the user's mur tiled its windows, moving the user's
/// own to make room.
final class RealScenarioHost: ScenarioHost {
    static let helper: URL = Bundle(for: RealScenarioHost.self).bundleURL.deletingLastPathComponent().appending(component: "MurTestWindows")

    /// `<tmp>/MurTestWindows.app`, around a copy of the helper.
    private static let helperApp: Result<URL, any Error> = Result {
        let app = FileManager.default.temporaryDirectory.appending(component: "mur-tests-\(getpid())/MurTestWindows.app")
        let macos = app.appending(component: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let binary = macos.appending(component: "MurTestWindows")
        try? FileManager.default.removeItem(at: binary)
        try FileManager.default.copyItem(at: helper, to: binary)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.mur.test-windows",
            "CFBundleExecutable": "MurTestWindows",
            "CFBundleName": "MurTestWindows",
            "CFBundlePackageType": "APPL",
            "LSBackgroundOnly": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appending(component: "Contents/Info.plist"))
        return binary
    }

    let system: any WindowSystem = RealWindowSystem()
    private var processes: [(process: Process, stdin: Pipe)] = []

    struct HelperDidNotStart: Error {}
    struct HelperIsNotBackgroundOnly: Error {}

    func open(_ windows: [ScenarioWindow], sizeStep: CGSize?) async throws -> (pid: pid_t, windowIds: [UInt32]) {
        let process = Process()
        process.executableURL = try Self.helperApp.get()
        process.arguments = windows.map { window in
            let f = window.frame
            var arg = "\(window.title):\(f.minX),\(f.minY),\(f.width),\(f.height)"
            arg += ":" + (window.minSize.map { "\($0.width),\($0.height)" } ?? "")
            arg += ":" + (sizeStep.map { "\($0.width),\($0.height)" } ?? "")
            if let max = window.maxSize { arg += ":\(max.width),\(max.height)" }
            return arg
        }
        let stdout = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardInput = stdin
        try process.run()
        processes.append((process, stdin))
        // A regular or accessory app's windows could be tiled by a mur running here.
        // It has no window yet; LaunchServices may call it regular for a
        // moment before it reads the Info.plist (seen once in five runs).
        var policy: NSApplication.ActivationPolicy? = nil
        for _ in 0 ..< 200 where policy != .prohibited {
            try await Task.sleep(for: .milliseconds(50))
            policy = NSRunningApplication(processIdentifier: process.processIdentifier)?.activationPolicy
        }
        guard policy == .prohibited else { throw HelperIsNotBackgroundOnly() }
        stdin.fileHandleForWriting.write(Data("open\n".utf8))
        // Killed if it isn't ready in time, which ends the read below.
        let isReady = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [process] in
            if !isReady.withLock({ $0 }) { process.terminate() }
        }
        let line = await Task.detached { String(decoding: stdout.fileHandleForReading.availableData, as: UTF8.self) }.value
        isReady.withLock { $0 = true }
        let words = line.split(whereSeparator: \.isWhitespace)
        guard words.first == "ready" else { throw HelperDidNotStart() }
        let ids = words.dropFirst().compactMap { UInt32($0) }
        let pid = process.processIdentifier
        // Accessibility lists the windows a moment after they are shown.
        for _ in 0 ..< 30 {
            if let listed = try? system.axWindowIds(pid: pid), Set(ids).isSubset(of: listed) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        return (pid, ids)
    }

    func settle() async {
        try? await Task.sleep(for: .milliseconds(400))
    }

    /// The test process is no `NSApplication`: NSWorkspace doesn't send it
    /// the app notifications (none came in five runs; the daemon gets them).
    let deliversWorkspaceEvents = false

    /// The app closes it (`MurTestWindows` has no close button to press).
    func close(pid: pid_t, windowId: UInt32) async {
        processes.first { $0.process.processIdentifier == pid }?.stdin.fileHandleForWriting.write(Data("close \(windowId)\n".utf8))
    }

    /// The helper quits when its stdin closes.
    func quit(pid: pid_t) async {
        guard let i = processes.firstIndex(where: { $0.process.processIdentifier == pid }) else { return }
        let (process, stdin) = processes.remove(at: i)
        try? stdin.fileHandleForWriting.close()
        await Task.detached { process.waitUntilExit() }.value
    }

    /// SIGSTOP: the process is still there, it just doesn't run.
    func setResponsive(pid: pid_t, _ value: Bool) async {
        kill(pid, value ? SIGCONT : SIGSTOP)
    }

    func tearDown() {
        for (process, stdin) in processes {
            kill(process.processIdentifier, SIGCONT)
            try? stdin.fileHandleForWriting.close() // the helper quits when its stdin closes
            process.terminate()
            process.waitUntilExit()
        }
        processes = []
    }
}
