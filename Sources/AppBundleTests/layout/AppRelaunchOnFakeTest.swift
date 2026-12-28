@testable import AppBundle
import Common
import XCTest

/// mur — AN APP RESTARTING, AND MUR RESTARTING, PLAYED OUT ON THE FAKE.
/// Several apps (`TestApp(pid:bundleId:)`), their windows saved by the real
/// save sweep, closed, opened again and registered as mur registers them
/// (`tryRegisterInStackingLayout`, `restoreWindowStateOnRegister`), the
/// coordinated restore run to its end. Each test is a bug seen on
/// 2026-12-27, with the filemanager under creeper on workspace 6.
@MainActor
final class AppRelaunchOnFakeTest: XCTestCase {
    // One instance per app for the whole run: an app's pid names it.
    static private let brave = TestApp(pid: 201, bundleId: "com.brave.Browser")
    static private let creeper = TestApp(pid: 202, bundleId: "lab.home.creeper")
    static private let files = TestApp(pid: 203, bundleId: "lab.home.filemanager")
    static private let notes = TestApp(pid: 204, bundleId: "com.apple.Notes")

    override func setUp() async throws {
        setUpWorkspacesForTests()
        for app in [Self.brave, Self.creeper, Self.files, Self.notes] {
            FakeWindowSystem.shared.addApp(pid: app.pid)
            app._windows = []
        }
    }

    private var six: Workspace { Workspace.get(byName: "6") }

    @discardableResult
    private func open(_ id: UInt32, _ app: TestApp, _ title: String, on workspace: Workspace) -> TestWindow {
        TestWindow.new(id: id, parent: workspace.rootTilingContainer, app: app, title: title)
    }

    /// The window closes: gone from the app, the tree and the grid, as a
    /// refresh's garbage collection leaves it.
    private func close(_ window: TestWindow) {
        let layout = window.nodeWorkspace?.stackingLayout
        window.closeAxWindow()
        _ = layout?.remove(window.windowId)
    }

    /// Brave | creeper over the filemanager, the rows 1.4 : 0.6, saved.
    private func workspaceSix() async -> (brave: TestWindow, creeper: TestWindow, files: TestWindow) {
        let b = open(1, Self.brave, "Yr - Brave", on: six)
        let c = open(2, Self.creeper, "creeper", on: six)
        let f = open(3, Self.files, "filemanager", on: six)
        six.stackingLayout.place(1, at: .soleSlot(lane: 0))
        six.stackingLayout.place(2, at: .single(lane: 1, slot: 0))
        six.stackingLayout.place(3, at: .single(lane: 1, slot: 1))
        six.stackingLayout.setLaneAbsoluteWidth(0.6, lane: 0)
        six.stackingLayout.setLaneAbsoluteWidth(0.4, lane: 1)
        six.stackingLayout.setSlotWeights(lane: 1, weights: [1.4, 0.6])
        return (b, c, f)
    }

    /// mur quits and starts again: the apps keep running, every window is
    /// registered on the focused workspace, and the startup restore sends
    /// each back. A Notes window closed long ago stays a ghost, so restore
    /// mode lasts (`restoreSettle`), as it does with any real arrangement.
    private func restartMur(_ windows: [TestWindow], registeredByTheStartupScan: Bool = true) async {
        let file = arrangementStore.url
        arrangementStore = ArrangementStore(url: file)
        resetCoordinatedRestoreForTests()
        // A new mur has read no title yet.
        lastKnownWindowTitles = [:]
        let main = focus.workspace
        for w in windows {
            _ = w.nodeWorkspace?.stackingLayout.remove(w.windowId)
            w.bind(to: main.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        }
        // The startup scan's task, or another (the focused-window lookup,
        // the new-window fast path) that got to the windows first.
        startupBatchIds = Set(windows.map(\.windowId))
        await $_isStartup.withValue(registeredByTheStartupScan) {
            for w in windows {
                tryRegisterInStackingLayout(w)
                restoreWindowStateOnRegister(w)
            }
        }
        startupBatchIds = []
        await coordinatedRestoreFinished()
        // The save the restore schedules (`persistWindowStateAfterOpen`):
        // in restore mode it only learns which window is which entry.
        await persistWindowStateNow()
    }

    private func saveWithAGhost() async {
        let n = open(9, Self.notes, "Notes", on: Workspace.get(byName: "7"))
        Workspace.get(byName: "7").stackingLayout.place(9, at: .soleSlot(lane: 0))
        setRestoreModeOverForTests(true)
        await persistWindowStateNow()
        close(n)
        await persistWindowStateNow()
    }

    private struct Grid: Equatable {
        let placements: [WindowId: TileSpan]
        let widths: [CGFloat]
        let heights: [[CGFloat]]
    }

    private func grid(_ ws: Workspace) -> Grid {
        let layout = ws.stackingLayout
        let used = layout.usedLanes
        return Grid(
            placements: layout.placements,
            widths: used.map { layout.laneWeight(lane: $0) },
            heights: used.map { lane in (0 ..< layout.slotCount(in: lane)).map { layout.slotWeight(lane: lane, slot: $0) } },
        )
    }

    // MARK: the bugs

    /// A reinstalled app took its FIRST ghost in column order: an old
    /// filemanager window's spot in column 0, not the one under creeper
    /// its window had a moment before (`Arrangement.bestGhost`).
    func testAReinstalledAppGoesWhereItsWindowWasLast() async {
        // An older filemanager window | Brave | creeper over the filemanager.
        let old = open(4, Self.files, "filemanager – Downloads", on: six)
        _ = open(1, Self.brave, "Yr - Brave", on: six)
        _ = open(2, Self.creeper, "creeper", on: six)
        let f = open(3, Self.files, "filemanager", on: six)
        six.stackingLayout.place(4, at: .soleSlot(lane: 0))
        six.stackingLayout.place(1, at: .soleSlot(lane: 1))
        six.stackingLayout.place(2, at: .single(lane: 2, slot: 0))
        six.stackingLayout.place(3, at: .single(lane: 2, slot: 1))
        setRestoreModeOverForTests(true)
        await persistWindowStateNow()
        close(old)
        await persistWindowStateNow()
        try? await Task.sleep(for: .milliseconds(5))
        close(f)
        await persistWindowStateNow()

        // Reinstalled: a new process, its window not titled yet.
        let again = open(10, Self.files, "", on: six)
        tryRegisterInStackingLayout(again)
        XCTAssertEqual(six.stackingLayout.placements[10], .single(lane: 1, slot: 1))
    }

    /// In restore mode a window back in its spot was placed a second time
    /// by the restore, rebuilt with every window restored there: the
    /// filemanager, closed and opened just after mur's reinstall, moved
    /// twice (`placedAtItsSpotIds`).
    func testAWindowBackInItsSpotDoesNotMoveAgainInRestoreMode() async {
        let (b, c, f) = await workspaceSix()
        await saveWithAGhost()
        await restartMur([b, c, f])
        XCTAssertTrue(isRestoringWindowState)
        XCTAssertEqual(six.stackingLayout.placements[3], .single(lane: 1, slot: 1))

        // The saved entry was claimed by the window that just closed, so the
        // restore falls back to the window memory: cells by index, for a
        // shape, and nothing is saved in restore mode, so it can be older
        // than the screen. Here: under Brave.
        windowMemory.remember(
            appId: Self.files.rawAppBundleId!, title: "filemanager", workspace: "6",
            shape: six.stackingLayout.shape, span: .single(lane: 0, slot: 1),
        )
        close(f)
        await persistWindowStateNow()
        let again = open(11, Self.files, "filemanager", on: six)
        tryRegisterInStackingLayout(again)
        XCTAssertTrue(placedAtItsSpotIds.contains(11), "its app's ghost cell")
        XCTAssertEqual(six.stackingLayout.placements[11], .single(lane: 1, slot: 1))
        let first = grid(six)
        restoreWindowStateOnRegister(again)
        await coordinatedRestoreFinished()
        XCTAssertEqual(grid(six), first)
    }

    /// A late window restored as a row of a column on screen took its own
    /// saved width for the column (`restoredLaneWidth`).
    func testALateWindowRestoredIntoAColumnKeepsItsWidth() async {
        let (b, c, f) = await workspaceSix()
        await saveWithAGhost()
        // The filemanager hasn't mapped when mur starts.
        _ = six.stackingLayout.remove(3)
        f.unbindFromParent()
        await restartMur([b, c])
        XCTAssertTrue(isRestoringWindowState)
        // The user narrows creeper's column meanwhile.
        six.stackingLayout.setLaneAbsoluteWidth(0.3, lane: 1)

        // The filemanager maps late, on the focused workspace.
        f.bind(to: focus.workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        tryRegisterInStackingLayout(f)
        restoreWindowStateOnRegister(f)
        await coordinatedRestoreFinished()
        XCTAssertTrue(f.nodeWorkspace === six)
        XCTAssertEqual(six.stackingLayout.placements[3], .single(lane: 1, slot: 1))
        XCTAssertEqual(six.stackingLayout.laneWeight(lane: 1), 0.3, accuracy: 1e-9)
    }

    /// At startup another task registered the windows first: two RustRover
    /// windows, in columns of their own, took each other's ghost cells
    /// (nothing is placed yet, so every saved entry is a ghost, and a
    /// window's title isn't read at startup), were marked back in their
    /// spot, and the restore left them so (`startupBatchIds`).
    func testWindowsRegisteredAtStartupByAnotherTaskAreStillRestored() async {
        let three = Workspace.get(byName: "3")
        let apps = open(1, Self.brave, "workspace – apps.yml", on: three)
        let ops = open(2, Self.brave, "workspace-infra – operations.rs", on: three)
        let c = open(3, Self.creeper, "creeper", on: three)
        three.stackingLayout.place(1, at: .soleSlot(lane: 0))
        three.stackingLayout.place(2, at: .single(lane: 1, slot: 0))
        three.stackingLayout.place(3, at: .single(lane: 1, slot: 1))
        let before = grid(three).placements
        await saveWithAGhost()
        // mur comes back on workspace 3 (`LastWorkspace`).
        _ = three.focusWorkspace()
        await restartMur([ops, apps, c], registeredByTheStartupScan: false)
        XCTAssertTrue(placedAtItsSpotIds.isEmpty)
        XCTAssertTrue(apps.nodeWorkspace === three)
        XCTAssertEqual(grid(three).placements, before)
    }

    /// TailRemote, floated as it registered (a window of one width), was
    /// put back in its saved cell by the startup restore.
    func testAWindowFloatedAsItRegistersStaysFloatingThroughTheRestore() async {
        let (b, c, f) = await workspaceSix()
        await saveWithAGhost()
        explicitlyFloatingWindowIds.insert(f.windowId)
        await restartMur([b, c, f])
        XCTAssertNil(six.stackingLayout.placements[f.windowId])
        XCTAssertFalse(Workspace.all.contains { $0.stackingLayout.placements[f.windowId] != nil })
    }

    /// The model itself: mur restarting brings workspace 6 back as it was.
    func testMurRestartingBringsTheWorkspaceBack() async {
        let (b, c, f) = await workspaceSix()
        let before = grid(six)
        await saveWithAGhost()
        await restartMur([b, c, f])
        XCTAssertEqual(grid(six).placements, before.placements)
        for (a, e) in zip(grid(six).widths, before.widths) { XCTAssertEqual(a, e, accuracy: 1e-9) }
        XCTAssertEqual(grid(six).heights, before.heights)
    }
}
