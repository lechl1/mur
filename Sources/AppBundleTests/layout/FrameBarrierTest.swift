@testable import AppBundle
import Foundation
import Testing

@Suite("FrameBarrier")
struct FrameBarrierTest {
    @Test func theClockWaitsForEveryWindowsFrame() {
        var b = FrameBarrier()
        b.resume(at: 0)
        let fast = b.wrote(1, at: 0)
        let slow = b.wrote(2, at: 0)
        b.landed(1, fast)
        b.tick(at: 0.016)
        #expect(b.clock == 0) // window 2 is still applying its frame
        b.landed(2, slow)
        b.tick(at: 0.032)
        #expect(abs(b.clock - 0.016) < 1e-9)
    }

    @Test func aSlowWindowIsWaitedForAtMostFrameWait() {
        var b = FrameBarrier()
        b.resume(at: 0)
        _ = b.wrote(1, at: 0)
        b.tick(at: 0.05)
        #expect(b.clock == 0)
        b.tick(at: FrameBarrier.frameWait + 0.01)
        #expect(b.clock > 0)
    }

    @Test func anOlderFramesLandingDoesNotRelease() {
        var b = FrameBarrier()
        let first = b.wrote(1, at: 0)
        _ = b.wrote(1, at: 0.01)
        b.landed(1, first)
        #expect(b.isWaiting(at: 0.02))
    }

    @Test func aHeldClockResumesWithoutJumping() {
        var b = FrameBarrier()
        b.resume(at: 0)
        b.tick(at: 1)
        #expect(b.clock == FrameBarrier.maxStep)
    }
}
