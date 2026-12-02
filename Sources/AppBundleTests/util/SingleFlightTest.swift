@testable import AppBundle
import Testing

/// What `MacWindow.getOrRegister` does with a window: registered once, keyed
/// by its id.
@MainActor
private final class Registry {
    var registered: [Int: String] = [:]
    var runs = 0
    var failNext = false
    let flight = SingleFlight<Int>()

    func getOrRegister(_ id: Int) async throws -> String {
        try await flight.run(id, existing: { registered[id] }) {
            runs += 1
            // The awaits of a registration (AX reads), during which another
            // caller asks for the same window.
            for _ in 0 ..< 20 { await Task.yield() }
            if failNext {
                failNext = false
                throw CancellationError()
            }
            registered[id] = "window \(id) #\(runs)"
            return "window \(id) #\(runs)"
        }
    }
}

@Suite("SingleFlight")
@MainActor
struct SingleFlightTest {
    /// The fast path, a full refresh and `getFocusedWindow` register one new
    /// window at once: the work runs once, and all three get its result.
    @Test func concurrentCallersShareOneRun() async throws {
        let registry = Registry()
        let fastPath = Task { @MainActor in try await registry.getOrRegister(7) }
        let refresh = Task { @MainActor in try await registry.getOrRegister(7) }
        let focused = Task { @MainActor in try await registry.getOrRegister(7) }
        let results = try await [fastPath.value, refresh.value, focused.value]
        #expect(registry.runs == 1)
        #expect(Set(results) == ["window 7 #1"])
    }

    @Test func otherKeysDoNotWait() async throws {
        let registry = Registry()
        let a = Task { @MainActor in try await registry.getOrRegister(1) }
        let b = Task { @MainActor in try await registry.getOrRegister(2) }
        _ = try await (a.value, b.value)
        #expect(registry.runs == 2)
    }

    /// The first registration cancelled (its refresh was): a waiter does the
    /// work itself instead of failing too or waiting forever.
    @Test func aFailedFirstRunLetsTheWaiterRun() async throws {
        let registry = Registry()
        registry.failNext = true
        let first = Task { @MainActor in try await registry.getOrRegister(7) }
        let second = Task { @MainActor in try await registry.getOrRegister(7) }
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await second.value == "window 7 #2")
        #expect(registry.runs == 2)
    }

    @Test func anExistingResultIsReturnedWithoutRunning() async throws {
        let registry = Registry()
        registry.registered[7] = "known"
        #expect(try await registry.getOrRegister(7) == "known")
        #expect(registry.runs == 0)
    }
}
