@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("WindowMemory")
struct WindowMemoryTest {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mur-test-\(UUID().uuidString).json")
    }

    @Test func roundTripsTiledKeyedByTitle() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let shape = LayoutShape.landscapeDefault
        let mem = WindowMemory(storeURL: url)
        mem.remember(appId: "com.app", title: "Doc A", workspace: "3", shape: shape, span: .single(lane: 2, slot: 1))
        mem.remember(appId: "com.app", title: "Doc B", workspace: "web", shape: shape, span: .single(lane: 0, slot: 0))
        mem.save()

        // Reload from disk — mode + span + workspace survive, and the title
        // distinguishes the two windows of the same app.
        let reloaded = WindowMemory(storeURL: url)
        let a = reloaded.recall(appId: "com.app", title: "Doc A", shape: shape)
        let b = reloaded.recall(appId: "com.app", title: "Doc B", shape: shape)
        #expect(a?.floating == false)
        #expect(a?.span == TileSpan.single(lane: 2, slot: 1))
        #expect(a?.workspace == "3")
        #expect(b?.span == TileSpan.single(lane: 0, slot: 0))
        #expect(b?.workspace == "web")
        #expect(reloaded.recall(appId: "com.app", title: "Doc C", shape: shape) == nil)
    }

    /// The app-span pool is the fallback when a title miss means mur can't
    /// tell which window is which. It must hand out cells WORKSPACE-MAJOR:
    /// ordering by cell alone interleaves the workspaces (every workspace
    /// has a lane 0), scattering an app's windows across workspaces they
    /// never lived in.
    @Test func tiledPoolIsOrderedByWorkspaceThenCell() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let shape = LayoutShape.landscapeDefault
        let mem = WindowMemory(storeURL: url)
        mem.remember(appId: "com.app", title: "w3 right", workspace: "3", shape: shape, span: .single(lane: 1, slot: 0))
        mem.remember(appId: "com.app", title: "w3 left", workspace: "3", shape: shape, span: .single(lane: 0, slot: 0))
        mem.remember(appId: "com.app", title: "w1 left", workspace: "1", shape: shape, span: .single(lane: 0, slot: 0))
        mem.remember(appId: "other.app", title: "nope", workspace: "1", shape: shape, span: .single(lane: 0, slot: 0))

        let pool = mem.recallTiledByApp(appId: "com.app", shape: shape)
        #expect(pool.map(\.workspace) == ["1", "3", "3"]) // other app excluded
        #expect(pool.map { $0.span.lane0 } == [0, 0, 1])
    }

    @Test func dominantWorkspaceIsWhereMostOfTheAppLives() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let shape = LayoutShape.landscapeDefault
        let mem = WindowMemory(storeURL: url)
        #expect(mem.dominantWorkspace(appId: "com.app", shape: shape) == nil)

        mem.remember(appId: "com.app", title: "a", workspace: "3", shape: shape, span: .single(lane: 0, slot: 0))
        mem.remember(appId: "com.app", title: "b", workspace: "3", shape: shape, span: .single(lane: 1, slot: 0))
        mem.remember(appId: "com.app", title: "c", workspace: "1", shape: shape, span: .single(lane: 0, slot: 0))
        #expect(mem.dominantWorkspace(appId: "com.app", shape: shape) == "3")

        // A tie breaks by name, so the answer doesn't flip between restarts.
        mem.remember(appId: "com.app", title: "d", workspace: "1", shape: shape, span: .single(lane: 1, slot: 0))
        #expect(mem.dominantWorkspace(appId: "com.app", shape: shape) == "1")
        #expect(mem.dominantWorkspace(appId: "unknown.app", shape: shape) == nil)
    }

    /// A file written before dates were kept (version 4) still loads.
    @Test func loadsAFileWithoutDates() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let old = """
            {"version":4,"entries":[{"key":{"appId":"com.app","windowTitle":"Doc"},"entry":{"lane0":1,"lane1":1,\
            "slot0":0,"slot1":0,"floating":false,"shape":{"lanes":6,"orientation":"landscape"},"workspace":"2"}}]}
            """
        try Data(old.utf8).write(to: url)
        let mem = WindowMemory(storeURL: url)
        let doc = mem.recall(appId: "com.app", title: "Doc", shape: .landscapeDefault)
        #expect(doc?.span == TileSpan.single(lane: 1, slot: 0))
        #expect(doc?.workspace == "2")
    }

    /// Nothing changed, nothing written: every popup registration used to
    /// rewrite a file of megabytes.
    @Test func savesOnlyWhenSomethingChanged() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let shape = LayoutShape.landscapeDefault
        let now = Date.now
        let mem = WindowMemory(storeURL: url)
        #expect(!mem.save())
        mem.remember(appId: "com.app", title: "a", workspace: "1", shape: shape, span: .single(lane: 0, slot: 0), now: now)
        #expect(mem.save())
        mem.remember(appId: "com.app", title: "a", workspace: "1", shape: shape, span: .single(lane: 0, slot: 0), now: now + 60)
        #expect(!mem.save())
        #expect(!WindowMemory(storeURL: url).save()) // a fresh load isn't a change
        mem.remember(appId: "com.app", title: "a", workspace: "1", shape: shape, span: .single(lane: 1, slot: 0), now: now + 120)
        #expect(mem.save())
        // An unchanged window seen a day later refreshes its date on disk.
        mem.remember(appId: "com.app", title: "a", workspace: "1", shape: shape, span: .single(lane: 1, slot: 0), now: now + 2 * 86400)
        #expect(mem.save())
    }

    /// Every tab title a browser ever had stayed in the memory: it keeps
    /// the most recent `maxEntriesPerApp` per app, other apps untouched.
    @Test func prunesEachAppToItsMostRecentEntries() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let shape = LayoutShape.landscapeDefault
        let now = Date.now
        let mem = WindowMemory(storeURL: url)
        let n = WindowMemory.maxEntriesPerApp + 10
        for i in 0 ..< n {
            mem.remember(
                appId: "browser", title: "tab \(i)", workspace: "1", shape: shape,
                span: .single(lane: 0, slot: 0), now: now + Double(i),
            )
        }
        mem.remember(appId: "other", title: "x", workspace: "1", shape: shape, span: .single(lane: 1, slot: 0), now: now)
        mem.save()

        let reloaded = WindowMemory(storeURL: url)
        #expect(reloaded.recallTiledByApp(appId: "browser", shape: shape).count == WindowMemory.maxEntriesPerApp)
        #expect(reloaded.recall(appId: "browser", title: "tab 0", shape: shape) == nil) // oldest gone
        #expect(reloaded.recall(appId: "browser", title: "tab \(n - 1)", shape: shape) != nil)
        #expect(reloaded.recall(appId: "other", title: "x", shape: shape) != nil)
    }

    @Test func forgetsEntriesNotSeenFor30Days() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let shape = LayoutShape.landscapeDefault
        let now = Date.now
        let mem = WindowMemory(storeURL: url)
        mem.remember(
            appId: "com.app", title: "old", workspace: "1", shape: shape, span: .single(lane: 0, slot: 0),
            now: now - WindowMemory.forgetAfter - 1,
        )
        mem.remember(appId: "com.app", title: "new", workspace: "1", shape: shape, span: .single(lane: 1, slot: 0), now: now)
        mem.prune(now: now)
        #expect(mem.recall(appId: "com.app", title: "old", shape: shape) == nil)
        #expect(mem.recall(appId: "com.app", title: "new", shape: shape) != nil)
    }
}
