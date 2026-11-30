@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("WindowAnimator")
struct WindowAnimatorTest {
    private let k: CGFloat = 1800
    private func rect(_ x: CGFloat, _ w: CGFloat) -> Rect { Rect(topLeftX: x, topLeftY: 0, width: w, height: 500) }

    @Test func springStartsWhereItIsAndSettlesAtTheTarget() {
        let s = RectSpring(from: rect(0, 400), to: rect(600, 400))
        #expect(s.position(at: 0, stiffness: k).isClose(to: rect(0, 400), eps: 0.01))
        #expect(!s.isSettled(at: 0.02, stiffness: k, eps: 0.75))
        #expect(s.isSettled(at: 0.5, stiffness: k, eps: 0.75))
        #expect(s.position(at: 0.5, stiffness: k).isClose(to: rect(600, 400), eps: 0.75))
    }

    /// Two windows starting together from rest are the same fraction of the
    /// way at every instant: a move's columns stay in lockstep.
    @Test func windowsStartedTogetherMoveInLockstep() {
        let a = RectSpring(from: rect(0, 400), to: rect(100, 400))
        let b = RectSpring(from: rect(0, 400), to: rect(900, 400))
        for t: CGFloat in [0.01, 0.03, 0.06, 0.1] {
            let fa = a.position(at: t, stiffness: k).topLeftX / 100
            let fb = b.position(at: t, stiffness: k).topLeftX / 900
            #expect(abs(fa - fb) < 1e-9)
        }
    }

    /// The reported stutter: a retarget used to restart from rest. Now the
    /// window carries on at the speed it had, and doesn't jump.
    @Test func retargetKeepsPositionAndVelocity() {
        let s = RectSpring(from: rect(0, 400), to: rect(600, 400))
        let t: CGFloat = 0.03
        let r = s.retargeted(to: rect(800, 400), at: t, stiffness: k)
        #expect(r.position(at: 0, stiffness: k).isClose(to: s.position(at: t, stiffness: k), eps: 1e-6))
        let v = s.velocity(at: t, stiffness: k)[0]
        #expect(v > 1000)
        #expect(abs(r.velocity(at: 0, stiffness: k)[0] - v) < 1e-6)
        #expect(r.isSettled(at: 0.6, stiffness: k, eps: 0.75))
    }

    @Test func shrinkingRightwardWritesTheSizeFirst() {
        // Right edge fixed, left edge moving right: shrink, then move.
        #expect(sizeFirst(from: rect(0, 600), to: rect(10, 590)))
    }

    @Test func growingLeftwardWritesThePositionFirst() {
        // Right edge fixed, left edge moving left: size first would poke
        // out past the right edge for a moment.
        #expect(!sizeFirst(from: rect(100, 500), to: rect(90, 510)))
    }
}
