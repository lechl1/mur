@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("LaunchCommand")
struct LaunchCommandTest {
    let now = Date(timeIntervalSinceReferenceDate: 1000)

    func parsed(_ args: [String]) -> LaunchCmdArgs? {
        if case .cmd(let cmd) = parseCmdArgs(args.slice), let launch = cmd as? LaunchCmdArgs { return launch }
        return nil
    }

    @Test func everythingAfterTheDashesIsTheProgramsEvenItsFlags() {
        let args = parsed(["launch", "--cwd", "/tmp", "--", "/usr/bin/open", "-n", "-b", "com.brave.Browser", "--args", "--new-window"])
        #expect(args?.command == ["/usr/bin/open", "-n", "-b", "com.brave.Browser", "--args", "--new-window"])
        #expect(args?.cwd == "/tmp")
    }

    @Test func noProgramIsAnError() {
        #expect(parsed(["launch", "--"]) == nil)
        #expect(parsed(["launch", "--app", "x"])?.command == [])
    }

    @Test func theAppComesFromTheCommand() {
        let ids = ["Brave Browser": "com.brave.Browser", "/Applications/Helium.app": "net.imput.helium"]
        let app = { (command: [String]) in launchedAppId(command, bundleId: { ids[$0] }) }
        #expect(app(["/usr/bin/open", "-n", "-b", "com.brave.Browser", "--args", "--new-window"]) == "com.brave.Browser")
        #expect(app(["open", "-a", "Brave Browser"]) == "com.brave.Browser")
        #expect(app(["/Applications/Helium.app/Contents/MacOS/Helium", "--new-window"]) == "net.imput.helium")
        // After --args, `-b` is the app's own argument.
        #expect(app(["open", "-n", "--args", "-b", "x"]) == nil)
        #expect(app(["ghostty"]) == nil)
    }

    @Test func aLaunchPlacesOneWindowOfItsApp() {
        var launches = PendingLaunches()
        launches.expect(appId: "com.brave.Browser", workspace: "5", now: now)
        #expect(launches.awaits(appId: "com.brave.Browser", now: now))
        #expect(launches.take(appId: "com.mitchellh.ghostty", now: now) == nil)
        #expect(launches.take(appId: "com.brave.Browser", now: now)?.workspace == "5")
        #expect(launches.take(appId: "com.brave.Browser", now: now) == nil)
        #expect(!launches.awaits(appId: "com.brave.Browser", now: now))
    }

    @Test func theOldestLaunchGoesFirst() {
        var launches = PendingLaunches()
        launches.expect(appId: "a", workspace: "1", now: now)
        launches.expect(appId: "a", workspace: "2", now: now.addingTimeInterval(1))
        #expect(launches.take(appId: "a", now: now.addingTimeInterval(2))?.workspace == "1")
        #expect(launches.take(appId: "a", now: now.addingTimeInterval(2))?.workspace == "2")
    }

    @Test func aWindowThatNeverCameIsGivenUpOn() {
        var launches = PendingLaunches()
        launches.expect(appId: "a", workspace: "1", now: now)
        let later = now.addingTimeInterval(PendingLaunches.span + 1)
        #expect(!launches.awaits(appId: "a", now: later))
        #expect(launches.take(appId: "a", now: later) == nil)
    }

    @Test func aFailedStartCancelsItsLaunch() {
        var launches = PendingLaunches()
        launches.expect(appId: "a", workspace: "1", now: now)
        launches.cancel(PendingLaunch(appId: "a", workspace: "1", deadline: now.addingTimeInterval(PendingLaunches.span)))
        #expect(launches.launches.isEmpty)
    }
}
