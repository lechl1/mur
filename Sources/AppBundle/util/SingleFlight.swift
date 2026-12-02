import Common

/// mur — one piece of work per key at a time. A second caller for a key whose
/// work is in flight waits for it, then takes its result (`existing`) instead
/// of doing the work again. If the first caller fails or is cancelled, the
/// next waiter does the work itself.
///
/// Window registration (`MacWindow.getOrRegister`) is the user: the fast path
/// (`syncWindowsOfApp`), a full refresh and `getFocusedWindow` all registered
/// one new window at once, each running the steps before the duplicate check,
/// and each took a `ClosedElsewhere` record (three "opened on" lines for one
/// window in one second, three records gone).
@MainActor
final class SingleFlight<Key: Hashable> {
    private var inFlight: [Key: AwaitableOneTimeBroadcastLatch] = [:]

    func run<T>(
        _ key: Key,
        existing: () -> T?,
        _ work: () async throws -> T,
    ) async throws -> T {
        while true {
            if let done = existing() { return done }
            if let latch = inFlight[key] {
                try await latch.await()
                continue
            }
            let latch = AwaitableOneTimeBroadcastLatch()
            inFlight[key] = latch
            defer {
                inFlight[key] = nil
                Task { await latch.signalToAll() }
            }
            return try await work()
        }
    }
}
