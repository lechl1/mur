@testable import AppBundle
import Common
import Foundation
import Testing

@Suite("LastWorkspace")
struct LastWorkspaceTest {
    @Test func showsEachMonitorsWorkspaceButTheFocusedOneIsLeftForFocus() {
        let saved = LastWorkspaces(focused: "3", byMonitor: ["Built-in": "3", "DELL": "7"])
        let plan = saved.plan(monitorNames: ["DELL", "Built-in"])
        #expect(plan.map(\.monitor) == [0])
        #expect(plan.map(\.workspace) == ["7"])
    }

    @Test func aMonitorThatIsGoneIsSkipped() {
        let saved = LastWorkspaces(focused: "2", byMonitor: ["DELL": "7"])
        #expect(saved.plan(monitorNames: ["Built-in"]).isEmpty)
    }

    @Test func storeRoundTrips() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-ws-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LastWorkspaceStore(url: url)
        #expect(store.load() == nil)
        let value = LastWorkspaces(focused: "5", byMonitor: ["Built-in": "5"])
        store.save(value)
        #expect(LastWorkspaceStore(url: url).load() == value)
    }
}
