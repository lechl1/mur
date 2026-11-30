@testable import AppBundle
import Common
import Foundation
import Testing

/// mur — sizes the user picked come back whenever a workspace returns to
/// the same shape (orientation, columns, rows per column).
@MainActor
@Suite("PreferredSizes")
struct PreferredSizesTest {
    private func store() -> (PreferredSizeStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-pref-\(UUID().uuidString).json")
        return (PreferredSizeStore(url: url), url)
    }

    private func setWidths(_ l: StackingLayout, _ widths: [CGFloat]) {
        var w = (0 ..< l.shape.lanes).map { l.laneWeight(lane: $0) }
        for (i, lane) in l.usedLanes.enumerated() { w[lane] = widths[i] }
        l.setLaneWeights(w)
    }

    @Test func theShapeIsColumnsThenRowsPerColumn() {
        let l = StackingLayout(shape: .landscapeDefault)
        #expect(l.signature == nil)
        l.place(1, at: .soleSlot(lane: 0))
        l.place(2, at: .single(lane: 1, slot: 0))
        l.place(3, at: .single(lane: 1, slot: 1))
        #expect(l.signature?.key == "landscape:1,2")
        let p = StackingLayout(shape: LayoutShape(orientation: .portrait, lanes: 4))
        p.place(1, at: .single(lane: 0, slot: 0))
        p.place(2, at: .single(lane: 0, slot: 1))
        p.place(3, at: .soleSlot(lane: 1))
        #expect(p.signature?.key == "portrait:2,1")
    }

    @Test func aShapeGetsBackTheSizesTheUserPicked() {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let l = StackingLayout(shape: .landscapeDefault)
        l.place(1, at: .soleSlot(lane: 0))
        l.place(2, at: .single(lane: 1, slot: 0))
        l.place(3, at: .single(lane: 1, slot: 1))
        s.layoutWillResolve(l, workspace: "1", allowed: true)
        // The user sizes this shape: 0.7 / 0.3, rows 1 : 3.
        setWidths(l, [0.7, 0.3])
        l.setSlotWeights(lane: 1, weights: [1, 3])
        s.learn(l)
        // Window 3 closes: another shape, no preference, nothing applied.
        l.remove(3)
        #expect(!s.layoutWillResolve(l, workspace: "1", allowed: true))
        setWidths(l, [0.5, 0.5])
        // It opens again under window 2: the shape's sizes come back.
        l.place(3, at: .single(lane: 1, slot: 1))
        #expect(s.layoutWillResolve(l, workspace: "1", allowed: true))
        #expect(abs(l.laneWeight(lane: 0) - 0.7) < 1e-9)
        #expect(abs(l.laneWeight(lane: 1) - 0.3) < 1e-9)
        #expect(l.slotWeight(lane: 1, slot: 1) == 3)
        // The shape holding, nothing is reapplied: a resize isn't fought.
        setWidths(l, [0.6, 0.4])
        #expect(!s.layoutWillResolve(l, workspace: "1", allowed: true))
        #expect(abs(l.laneWeight(lane: 0) - 0.6) < 1e-9)
    }

    @Test func notOnTheFirstLayoutNorWhenNotAllowed() {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let l = StackingLayout(shape: .landscapeDefault)
        l.place(1, at: .soleSlot(lane: 0))
        setWidths(l, [0.3])
        s.learn(l)
        setWidths(l, [0.4])
        // First layout of the workspace (startup): the restore's widths stay.
        #expect(!s.layoutWillResolve(l, workspace: "2", allowed: true))
        l.place(2, at: .soleSlot(lane: 1))
        #expect(!s.layoutWillResolve(l, workspace: "2", allowed: true))
        l.remove(2)
        #expect(!s.layoutWillResolve(l, workspace: "2", allowed: false))
        #expect(abs(l.laneWeight(lane: 0) - 1) < 1e-9) // the close filled; not overridden
    }

    @Test func anEmptiedWorkspaceGivesItsNextWindowTheOneColumnSizes() {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let l = StackingLayout(shape: .landscapeDefault)
        l.place(1, at: .soleSlot(lane: 0))
        l.place(2, at: .soleSlot(lane: 1))
        s.layoutWillResolve(l, workspace: "3", allowed: true)
        let single = StackingLayout(shape: .landscapeDefault)
        single.place(9, at: .soleSlot(lane: 0))
        single.setLaneWeights([0.45] + Array(repeating: 0.4, count: single.shape.lanes - 1))
        s.learn(single)
        l.remove(1)
        l.remove(2)
        s.layoutWillResolve(l, workspace: "3", allowed: true)
        l.place(5, at: .soleSlot(lane: 0))
        #expect(s.layoutWillResolve(l, workspace: "3", allowed: true))
        #expect(abs(l.laneWeight(lane: 0) - 0.45) < 1e-9)
    }

    /// mur quits right after a resize: the debounced save would die with
    /// it, so the quit writes it out.
    @Test func aResizeJustBeforeQuittingIsKept() {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let l = StackingLayout(shape: .landscapeDefault)
        l.place(1, at: .soleSlot(lane: 0))
        l.place(2, at: .soleSlot(lane: 1))
        setWidths(l, [0.65, 0.35])
        s.learn(l)
        #expect(PreferredSizeStore(url: url).byKey.isEmpty) // not written yet
        s.flush()
        let restarted = PreferredSizeStore(url: url)
        #expect(restarted.byKey["landscape:1,1"]?.widths == [0.65, 0.35])
        // The next run applies it on the shape's next change.
        let next = StackingLayout(shape: .landscapeDefault)
        next.place(1, at: .soleSlot(lane: 0))
        restarted.layoutWillResolve(next, workspace: "1", allowed: true)
        next.place(2, at: .soleSlot(lane: 1))
        #expect(restarted.layoutWillResolve(next, workspace: "1", allowed: true))
        #expect(abs(next.laneWeight(lane: 0) - 0.65) < 1e-9)
    }

    @Test func preferencesSurviveARestart() {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let l = StackingLayout(shape: .landscapeDefault)
        l.place(1, at: .soleSlot(lane: 0))
        setWidths(l, [0.55])
        s.learn(l)
        s.save()
        #expect(PreferredSizeStore(url: url).byKey["landscape:1"]?.widths == [0.55])
    }
}
