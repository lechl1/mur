import AppKit
import Common
import Foundation

/// Persistent per-window state store, keyed by (app bundle id, window title)
/// and `LayoutShape`. Records whether a window was **floating** or **tiled**
/// (and, when tiled, its `TileSpan`). On restart mur restores each window to
/// the same mode/position instead of re-running the placement heuristic.
///
/// The window TITLE is part of the key so multiple windows of the same app
/// (e.g. several browser windows) each restore to their own state. Keyed by
/// `LayoutShape` first so a workspace's landscape vs portrait memories don't
/// cross-contaminate when a monitor rotates.
///
/// Persisted to `~/.config/mur/window-memory.json`.
struct WindowMemoryKey: Hashable, Codable {
    let appId: String
    // periphery:ignore - read through the synthesized Hashable/Codable
    // conformance: the title is half of the key that tells two windows
    // of the same app apart.
    let windowTitle: String
}

/// A remembered window mode: floating, or tiled at a span, plus the
/// workspace it lived in. The `span` fixes its position relative to the
/// other windows in that workspace's grid.
struct StoredWindowState: Equatable {
    var floating: Bool
    /// The window's tile. Ignored while `floating`; kept so an un-float can
    /// restore the previous tile.
    var span: TileSpan
    /// Name of the workspace the window belonged to (empty = unknown).
    var workspace: String
}

struct WindowMemoryEntry: Codable, Equatable {
    let shape: LayoutShape
    let lane0: Int
    let lane1: Int
    let slot0: Int
    let slot1: Int
    let floating: Bool
    let workspace: String

    init(shape: LayoutShape, state: StoredWindowState) {
        self.shape = shape
        self.lane0 = state.span.lane0
        self.lane1 = state.span.lane1
        self.slot0 = state.span.slot0
        self.slot1 = state.span.slot1
        self.floating = state.floating
        self.workspace = state.workspace
    }

    var state: StoredWindowState {
        StoredWindowState(
            floating: floating,
            span: TileSpan(lane0: lane0, lane1: lane1, slot0: slot0, slot1: slot1),
            workspace: workspace,
        )
    }

    // Codable migration:
    //  - v1 payloads encoded a single `lane` field → decode as lane0 == lane1.
    //  - pre-floating payloads have no `floating` field → default to false.
    //  - pre-workspace payloads have no `workspace` field → default to "".
    enum CodingKeys: String, CodingKey {
        case shape, lane, lane0, lane1, slot0, slot1, floating, workspace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.shape = try c.decode(LayoutShape.self, forKey: .shape)
        self.slot0 = try c.decode(Int.self, forKey: .slot0)
        self.slot1 = try c.decode(Int.self, forKey: .slot1)
        if let l0 = try c.decodeIfPresent(Int.self, forKey: .lane0),
           let l1 = try c.decodeIfPresent(Int.self, forKey: .lane1)
        {
            self.lane0 = l0
            self.lane1 = l1
        } else {
            let lane = try c.decode(Int.self, forKey: .lane)
            self.lane0 = lane
            self.lane1 = lane
        }
        self.floating = try c.decodeIfPresent(Bool.self, forKey: .floating) ?? false
        self.workspace = try c.decodeIfPresent(String.self, forKey: .workspace) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shape, forKey: .shape)
        try c.encode(lane0, forKey: .lane0)
        try c.encode(lane1, forKey: .lane1)
        try c.encode(slot0, forKey: .slot0)
        try c.encode(slot1, forKey: .slot1)
        try c.encode(floating, forKey: .floating)
        try c.encode(workspace, forKey: .workspace)
    }
}

final class WindowMemory {
    private var entries: [LayoutShape: [WindowMemoryKey: StoredWindowState]] = [:]
    /// mur — when each entry was last remembered. Kept beside the states
    /// (not in `StoredWindowState`) so remembering an unchanged window
    /// doesn't count as a change. Entries from a file written before dates
    /// were kept have none and count as the oldest.
    private var lastSeen: [LayoutShape: [WindowMemoryKey: Date]] = [:]
    /// Whether anything changed since the last load or save: `save()` writes
    /// only then. The file grew to megabytes, and every popup registration
    /// rewrote it (`runCoordinatedRestore`).
    private var dirty = false
    private let storeURL: URL

    /// mur — the memory is pruned (`prune`) to at most this many entries
    /// per app, the most recently seen first. A browser's every tab title
    /// used to stay forever: 3719 Brave entries of 7309.
    static let maxEntriesPerApp = 64
    /// … and to entries seen within this span.
    static let forgetAfter: TimeInterval = 30 * 24 * 3600
    /// An unchanged entry's date is refreshed on disk at most this often,
    /// so the sweep after every move doesn't rewrite the file for it.
    static let lastSeenResolution: TimeInterval = 24 * 3600

    init(storeURL: URL = WindowMemory.defaultStoreURL()) {
        self.storeURL = storeURL
        load()
    }

    static func defaultStoreURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("mur", isDirectory: true)
            .appendingPathComponent("window-memory.json")
    }

    // MARK: lookup

    /// The remembered cell for this window, if any.
    ///
    /// mur — a FLOATING entry is a miss: a window never starts floating, not
    /// even on restore. Those entries were mostly written while a window was
    /// only briefly floating (the old float-first mount, an auto-float), and
    /// replaying them pinned windows floating across every restart.
    func recall(appId: String, title: String, shape: LayoutShape) -> StoredWindowState? {
        entries[shape]?[WindowMemoryKey(appId: appId, windowTitle: title)].flatMap { $0.floating ? nil : $0 }
    }

    /// mur — every TILED state remembered for `appId`, ordered by WORKSPACE
    /// first and then by cell (lane, then slot). Used as the fallback when
    /// the exact title misses: plenty of apps rewrite their title as you use
    /// them (a browser shows the current tab, a terminal shows the running
    /// command), so an exact-title-only memory forgets those windows on
    /// every restart and they land wherever the heuristic drops them.
    /// Handing this app's windows its remembered cells in order keeps their
    /// relative layout stable even when no single title matches.
    ///
    /// Ordering by workspace matters: sorting by cell alone interleaves the
    /// workspaces (every workspace has a lane 0), so N windows of one app
    /// spread over several workspaces got handed cells in an order that had
    /// nothing to do with where they came from. Workspace-major order fills
    /// one workspace's columns before moving to the next.
    func recallTiledByApp(appId: String, shape: LayoutShape) -> [StoredWindowState] {
        (entries[shape] ?? [:])
            .filter { $0.key.appId == appId && !$0.value.floating }
            .map(\.value)
            .sorted {
                ($0.workspace, $0.span.lane0, $0.span.slot0)
                    < ($1.workspace, $1.span.lane0, $1.span.slot0)
            }
    }

    /// How many TILED windows are remembered in total, across every shape.
    /// The restore uses it as the count of windows still to be steered: once
    /// that many have been claimed there is nothing left to restore, so
    /// restore mode can end before its deadline.
    func tiledEntryCount() -> Int {
        entries.values.reduce(0) { $0 + $1.values.count { !$0.floating } }
    }

    /// mur — the workspace this app's windows are remembered in, or `nil` if
    /// nothing is remembered for it. Ties (an app spread over several
    /// workspaces) break towards the workspace holding the most of its
    /// windows, then by name so the answer is stable across restarts.
    ///
    /// The restore needs this because macOS has no workspaces: at startup
    /// EVERY window is registered into whichever workspace happens to be
    /// active, so a window mur can't recognise (title rewritten, and its
    /// app's remembered cells already handed out) would otherwise stay
    /// there — the "windows jump back to the first workspace" symptom.
    /// Falling back to where the app lives keeps it off workspace 1.
    func dominantWorkspace(appId: String, shape: LayoutShape) -> String? {
        var counts: [String: Int] = [:]
        for (key, state) in entries[shape] ?? [:] where key.appId == appId && !state.workspace.isEmpty {
            counts[state.workspace, default: 0] += 1
        }
        return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    // MARK: mutation

    /// Remember the window as TILED at `span` in `workspace`.
    func remember(appId: String, title: String, workspace: String, shape: LayoutShape, span: TileSpan, now: Date = .now) {
        let key = WindowMemoryKey(appId: appId, windowTitle: title)
        let state = StoredWindowState(floating: false, span: span, workspace: workspace)
        if entries[shape]?[key] != state {
            entries[shape, default: [:]][key] = state
            dirty = true
        }
        let seen = lastSeen[shape]?[key]
        if seen.map({ now.timeIntervalSince($0) >= Self.lastSeenResolution }) ?? true { dirty = true }
        lastSeen[shape, default: [:]][key] = now
    }

    /// mur — forget entries not seen for `forgetAfter`, and keep at most
    /// `maxEntriesPerApp` per app (across shapes), the most recent ones.
    /// Undated entries (an older file) sort oldest but aren't expired by
    /// age: they have no age to go by.
    func prune(now: Date = .now) {
        var byApp: [String: [(shape: LayoutShape, key: WindowMemoryKey, seen: Date?)]] = [:]
        for (shape, byKey) in entries {
            for key in byKey.keys {
                byApp[key.appId, default: []].append((shape, key, lastSeen[shape]?[key]))
            }
        }
        for (_, list) in byApp {
            let ranked = list.sorted { ($0.seen ?? .distantPast) > ($1.seen ?? .distantPast) }
            for (i, item) in ranked.enumerated() {
                let expired = item.seen.map { now.timeIntervalSince($0) > Self.forgetAfter } ?? false
                guard expired || i >= Self.maxEntriesPerApp else { continue }
                entries[item.shape]?[item.key] = nil
                lastSeen[item.shape]?[item.key] = nil
                dirty = true
            }
        }
    }

    // MARK: persistence

    private struct OnDisk: Codable {
        // periphery:ignore - the on-disk schema marker. Write-only by
        // design: it exists so a future reader can tell versions apart.
        let version: Int
        let entries: [Keyed]
    }
    private struct Keyed: Codable {
        // periphery:ignore - read in `load()` (`byShape[keyed.key] = …`).
        // Periphery's assign-only-property heuristic misses the read
        // because the value is reached through a decoded aggregate.
        let key: WindowMemoryKey
        let entry: WindowMemoryEntry
        /// Absent in files written before version 5.
        let lastSeen: Date?
    }

    func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        guard let decoded = try? JSONDecoder().decode(OnDisk.self, from: data) else { return }
        var rebuilt: [LayoutShape: [WindowMemoryKey: StoredWindowState]] = [:]
        var seen: [LayoutShape: [WindowMemoryKey: Date]] = [:]
        for keyed in decoded.entries {
            rebuilt[keyed.entry.shape, default: [:]][keyed.key] = keyed.entry.state
            if let date = keyed.lastSeen { seen[keyed.entry.shape, default: [:]][keyed.key] = date }
        }
        entries = rebuilt
        lastSeen = seen
        dirty = false
        prune() // an oversized file is cut down on its next save
    }

    /// Write the memory if it changed since it was loaded or last saved.
    /// Returns whether it wrote.
    @discardableResult
    func save() -> Bool {
        guard dirty else { return false }
        prune()
        dirty = false
        var flat: [Keyed] = []
        for (shape, byKey) in entries {
            for (key, state) in byKey {
                flat.append(Keyed(key: key, entry: WindowMemoryEntry(shape: shape, state: state), lastSeen: lastSeen[shape]?[key]))
            }
        }
        let payload = OnDisk(version: 5, entries: flat)
        let dir = storeURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(payload) else { return false }
        try? data.write(to: storeURL, options: .atomic)
        return true
    }
}
