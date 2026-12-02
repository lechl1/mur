@testable import AppBundle
import Common
import Foundation
import Testing

/// A layout pass writes only the windows whose frame changed: a refresh
/// used to rewrite every window on every mouse-up, focus change and command.
@Suite("unchanged frames", .serialized)
@MainActor
struct UnchangedFrameTest {
    init() { setUpWorkspacesForTests() }

    private let cell = Rect(topLeftX: 100, topLeftY: 50, width: 800, height: 600)

    @Test func aFrameIsWrittenUnlessMurPlacedItThereLast() {
        #expect(frameNeedsWrite(placed: nil, target: cell))
        #expect(!frameNeedsWrite(placed: cell, target: cell))
        #expect(!frameNeedsWrite(placed: Rect(topLeftX: 100.2, topLeftY: 50, width: 800, height: 600), target: cell))
        #expect(frameNeedsWrite(placed: Rect(topLeftX: 100, topLeftY: 50, width: 790, height: 600), target: cell))
    }

    @Test func aSettledWindowAtItsTargetIsNotWrittenAgain() {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: "a").rootTilingContainer)
        WindowAnimator.shared.animateBatch([(window: window, from: nil, to: cell)])
        #expect(window.frameWrites.count == 1)
        #expect(window.placedFrame.map { $0.isClose(to: cell, eps: 0.01) } == true)
        // The next refreshes: same target, the window hasn't moved.
        WindowAnimator.shared.animateBatch([(window: window, from: cell, to: cell)])
        WindowAnimator.shared.animateBatch([(window: window, from: nil, to: cell)])
        #expect(window.frameWrites.count == 1)
    }

    /// Moved or resized by something else: mur puts it back.
    @Test func aWindowMovedBehindMursBackIsWrittenAgain() {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: "a").rootTilingContainer)
        WindowAnimator.shared.animateBatch([(window: window, from: nil, to: cell)])
        window.frameChangedElsewhere()
        WindowAnimator.shared.animateBatch([(window: window, from: cell, to: cell)])
        #expect(window.frameWrites.count == 2)
    }

    /// Any other write of mur's (the fill check, the hidden-size pass)
    /// leaves the window somewhere the placed frame doesn't describe.
    @Test func anotherWriteForgetsThePlacedFrame() {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: "a").rootTilingContainer)
        WindowAnimator.shared.animateBatch([(window: window, from: nil, to: cell)])
        window.setAxFrame(nil, CGSize(width: 400, height: 300))
        #expect(window.placedFrame == nil)
        WindowAnimator.shared.animateBatch([(window: window, from: cell, to: cell)])
        #expect(window.frameWrites.count == 3)
    }

    @Test func aHiddenSpotIsTheSameCornerOfTheSameMonitor() {
        let monitor = Rect(topLeftX: 0, topLeftY: 25, width: 1920, height: 1055)
        let spot = HiddenSpot(corner: .bottomRightCorner, monitor: monitor)
        #expect(spot.isSame(as: HiddenSpot(corner: .bottomRightCorner, monitor: monitor)))
        #expect(!spot.isSame(as: HiddenSpot(corner: .bottomLeftCorner, monitor: monitor)))
        #expect(!spot.isSame(as: HiddenSpot(corner: .bottomRightCorner, monitor: Rect(topLeftX: 1920, topLeftY: 0, width: 1080, height: 1920))))
    }
}
