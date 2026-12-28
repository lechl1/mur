@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor @Suite struct FloatingRowTest {
    let screen = Rect(topLeftX: 0, topLeftY: 40, width: 2000, height: 1000)

    @Test func theyGoSideBySideCentred() {
        let sizes = [CGSize(width: 500, height: 600), CGSize(width: 300, height: 200)]
        let origins = FloatingRow.origins(sizes, in: screen, gap: 20)
        // 500 + 20 + 300 = 820: from (2000 - 820) / 2 = 590.
        #expect(origins == [CGPoint(x: 590, y: 240), CGPoint(x: 1110, y: 440)])
    }

    @Test func tooWideTheyOverlapEvenlyEdgeToEdge() {
        let sizes = Array(repeating: CGSize(width: 900, height: 400), count: 3)
        let origins = FloatingRow.origins(sizes, in: screen, gap: 20)
        #expect(origins.map(\.x) == [0, 550, 1100]) // the last ends on the edge
        // Taller than the screen: from its top.
        #expect(FloatingRow.origins([CGSize(width: 2500, height: 1200)], in: screen) == [CGPoint(x: 0, y: 40)])
    }
}

@MainActor @Suite struct FloatingWindowStoreTest {
    let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func float(_ id: UInt32, pid: Int32 = 7, app: String = "com.reddawn.tailremote", title: String = "TailRemote", on ws: String = "3") -> SavedFloat {
        SavedFloat(appId: app, title: title, pid: pid, windowId: id, workspace: ws, x: 0.4, y: 0.3, width: 500, height: 615)
    }

    /// mur restarted: the very same window takes its entry, whatever it is.
    @Test func theSameWindowGoesBack() {
        let store = FloatingWindowStore()
        store.save(open: [float(1), float(2, app: "com.mitchellh.ghostty", title: "notes")], at: t0)
        #expect(store.take(appId: "com.mitchellh.ghostty", title: nil, pid: 7, windowId: 2, floatsAnyway: false)?.workspace == "3")
        // A new Ghostty window doesn't float because one did.
        store.save(open: [float(1)], at: t0)
        #expect(store.take(appId: "com.mitchellh.ghostty", title: "notes", pid: 7, windowId: 9, floatsAnyway: false) == nil)
    }

    /// The app restarted: a window that floats anyway (TailRemote, one
    /// width) takes its app's closed entry, the same title first.
    @Test func aRelaunchedAppsFloatTakesItsClosedEntry() {
        let store = FloatingWindowStore()
        store.save(open: [float(1, title: "TailRemote", on: "3"), float(2, title: "Settings", on: "5")], at: t0)
        store.save(open: [], at: t0 + 10) // quit
        let open = store.take(appId: "com.reddawn.tailremote", title: "Settings", pid: 8, windowId: 20, floatsAnyway: true)
        #expect(open?.workspace == "5")
        #expect(store.take(appId: "com.reddawn.tailremote", title: "", pid: 8, windowId: 21, floatsAnyway: true)?.workspace == "3")
        #expect(store.take(appId: "com.reddawn.tailremote", title: "", pid: 8, windowId: 22, floatsAnyway: true) == nil)
    }

    @Test func closedEntriesAreKeptAWhileAndOnDisk() {
        let url = FileManager.default.temporaryDirectory.appending(component: "floats-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = FloatingWindowStore(url: url)
        store.save(open: [float(1)], at: t0)
        store.save(open: [], at: t0 + 1)
        #expect(FloatingWindowStore(url: url).entries.map(\.closedAt) == [t0 + 1])
        store.save(open: [], at: t0 + FloatingWindowStore.keepClosed + 2)
        #expect(FloatingWindowStore(url: url).entries.isEmpty)
    }

    @Test func aSavedSpotStaysOnItsMonitor() {
        let monitor = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800)
        let frame = savedFloatFrame(SavedFloat(appId: "a", title: "", pid: 1, windowId: 1, workspace: "1", x: 0.9, y: 0.5, width: 500, height: 300), on: monitor)
        #expect(frame.topLeftCorner == CGPoint(x: 500, y: 400))
    }
}

/// On the fake: a sweep saves the floating windows with their workspace
/// and spot, and an opening float lines up with the others.
@MainActor @Suite(.serialized) struct FloatingWindowsOnFakeTest {
    init() { setUpWorkspacesForTests() }

    private func floating(_ id: UInt32, _ rect: Rect, on ws: Workspace) -> TestWindow {
        let w = TestWindow.new(id: id, parent: ws, rect: rect)
        explicitlyFloatingWindowIds.insert(id)
        return w
    }

    @Test func aSweepSavesEachFloatWithItsWorkspace() async {
        let three = Workspace.get(byName: "3")
        _ = floating(5, Rect(topLeftX: 960, topLeftY: 270, width: 500, height: 615), on: three)
        _ = TestWindow.new(id: 6, parent: three, rect: Rect(topLeftX: 0, topLeftY: 0, width: 300, height: 300)) // floating, not on purpose
        let store = FloatingWindowStore()
        await persistWindowStateNow(memory: WindowMemory(), arrangement: ArrangementStore(), terminals: TerminalSessionStore(), floats: store)
        let saved = store.entries
        #expect(saved.map(\.windowId) == [5])
        #expect(saved.first?.workspace == "3")
        #expect(saved.first?.x == 0.5)
        #expect(saved.first?.y == 0.25)
    }

    @Test func anOpeningFloatLinesUpWithTheOthers() async throws {
        let ws = focus.workspace
        let a = floating(5, Rect(topLeftX: 1200, topLeftY: 100, width: 400, height: 300), on: ws)
        let b = floating(6, Rect(topLeftX: 100, topLeftY: 500, width: 300, height: 200), on: ws)
        let new = floating(7, Rect(topLeftX: 0, topLeftY: 0, width: 500, height: 400), on: ws)
        await alignFloatingWindows(on: ws, newest: new)
        // On screen left to right b, a, then the new one: 300 + 400 + 500 + 2 gaps.
        let left = (1920 - (1200 + 2 * FloatingRow.gap)) / 2
        #expect(try await b.getAxRect()?.topLeftCorner == CGPoint(x: left, y: 440))
        #expect(try await a.getAxRect()?.topLeftCorner == CGPoint(x: left + 300 + FloatingRow.gap, y: 390))
        #expect(try await new.getAxRect()?.topLeftCorner == CGPoint(x: left + 700 + 2 * FloatingRow.gap, y: 340))
    }
}
