import AppKit
import Common

/// mur — FLOATING WINDOWS KEEP THEIR WORKSPACE, AND A NEW ONE LINES UP.
///
/// The arrangement saves the grid only, so a floating window (TailRemote,
/// a window of one width; anything the user or a rule floated) came back
/// after a mur restart on whichever workspace was on screen. Every window
/// floated on purpose (`explicitlyFloatingWindowIds`) is saved here with
/// its workspace and its spot (`~/.config/mur/floating-windows.json`): its
/// top-left as a fraction of its monitor, so a hidden workspace's window
/// saves where it was before it was parked, and its size.
///
/// A window registering takes its saved float: by pid and window id (both
/// survive mur's restart), else, for a window that floats from the start
/// anyway, by app and title (the app restarted). It goes back to that
/// workspace and spot, floating. Only the very same window is floated
/// again because it was: "floating is never persisted" kept windows that
/// floated for a moment floating for good.
struct SavedFloat: Codable, Equatable {
    let appId: String
    let title: String
    let pid: Int32
    let windowId: UInt32
    let workspace: String
    /// Top-left, as a fraction of its monitor's rect.
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    /// Open at the last save; else when the save first found it gone.
    var closedAt: Date? = nil
}

@MainActor
final class FloatingWindowStore {
    /// A closed window's entry is kept this long, for its app's relaunch.
    static let keepClosed: TimeInterval = 30 * 24 * 3600
    static let maxClosedPerApp = 8

    private let url: URL?
    private(set) var entries: [SavedFloat] = []

    init(url: URL? = nil) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SavedFloat].self, from: data) else { return }
        entries = decoded
    }

    static func defaultURL() -> URL { murStateDirectory.appendingPathComponent("floating-windows.json") }

    /// The floats open now replace their old entries; a window no longer
    /// open stays as closed for a while. Writes only when something changed.
    func save(open: [SavedFloat], at now: Date = .now) {
        let openIds = Set(open.map(\.windowKey))
        var next = open
        for var e in entries where !openIds.contains(e.windowKey) {
            if e.closedAt == nil { e.closedAt = now }
            if let closed = e.closedAt, now.timeIntervalSince(closed) <= Self.keepClosed { next.append(e) }
        }
        // Each app's most recently closed few.
        var perApp: [String: Int] = [:]
        next = next.sorted { ($0.closedAt ?? .distantFuture) > ($1.closedAt ?? .distantFuture) }.filter { e in
            guard e.closedAt != nil else { return true }
            perApp[e.appId, default: 0] += 1
            return perApp[e.appId]! <= Self.maxClosedPerApp
        }
        guard next != entries else { return }
        entries = next
        write()
    }

    /// The saved float of a window registering now; see the type's note.
    func take(appId: String, title: String?, pid: Int32, windowId: UInt32, floatsAnyway: Bool) -> SavedFloat? {
        var index = entries.firstIndex { $0.pid == pid && $0.windowId == windowId }
        if index == nil, floatsAnyway {
            let closed = entries.indices.filter { entries[$0].appId == appId && entries[$0].closedAt != nil }
            index = closed.first { title != nil && entries[$0].title == title }
                ?? closed.max { entries[$0].closedAt! < entries[$1].closedAt! }
        }
        guard let index else { return nil }
        let entry = entries.remove(at: index)
        write()
        return entry
    }

    private func write() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(entries) else { return }
        try? writePrivately(data, to: url)
    }
}

extension SavedFloat {
    /// The window it is: pid and window id.
    fileprivate var windowKey: String { "\(pid):\(windowId)" }
}

@MainActor var floatingWindowStore = FloatingWindowStore(url: isUnitTest ? nil : FloatingWindowStore.defaultURL())

/// The windows floated on purpose, every workspace's.
@MainActor
func explicitlyFloatingWindows() -> [Window] {
    Workspace.all.flatMap { ws in ws.floatingWindows.filter { explicitlyFloatingWindowIds.contains($0.windowId) } }
}

/// Save every window floated on purpose, from the sweep's snapshot.
@MainActor
func captureFloatingWindows(_ snapshot: WindowStateSnapshot, into store: FloatingWindowStore = floatingWindowStore) {
    var open: [SavedFloat] = []
    for window in explicitlyFloatingWindows() {
        guard let workspace = window.nodeWorkspace, let title = snapshot.titles[window.windowId],
              let spot = window.proportionalSpot(frame: snapshot.frames[window.windowId]),
              let size = snapshot.frames[window.windowId]?.size ?? window.lastFloatingSize else { continue }
        open.append(SavedFloat(
            appId: window.app.rawAppBundleId ?? "", title: normalizedSessionTitle(title) ?? title,
            pid: window.app.pid, windowId: window.windowId, workspace: workspace.name,
            x: spot.x, y: spot.y, width: size.width, height: size.height,
        ))
    }
    store.save(open: open)
}

/// Where a saved float goes on `monitor` (a rect), kept on it.
func savedFloatFrame(_ saved: SavedFloat, on monitor: Rect) -> Rect {
    let width = min(saved.width, monitor.width), height = min(saved.height, monitor.height)
    let x = (monitor.topLeftX + monitor.width * saved.x).coerce(in: monitor.minX ... max(monitor.minX, monitor.maxX - width))
    let y = (monitor.topLeftY + monitor.height * saved.y).coerce(in: monitor.minY ... max(monitor.minY, monitor.maxY - height))
    return Rect(topLeftX: x, topLeftY: y, width: saved.width, height: saved.height)
}

/// mur — A FLOATING WINDOW THAT OPENS LINES UP WITH THE OTHERS, ONCE.
/// Every floating window of the workspace goes side by side in one row,
/// in the order they are on screen, the new one last, the row centred on
/// the monitor and each window centred on its height. Too wide for the
/// screen, they overlap evenly from edge to edge instead. Only when one
/// opens: moved afterwards, they stay where the user puts them.
enum FloatingRow {
    static let gap: CGFloat = 16

    /// The top-left of each window, in the order of `sizes`.
    static func origins(_ sizes: [CGSize], in area: Rect, gap: CGFloat = gap) -> [CGPoint] {
        guard !sizes.isEmpty else { return [] }
        let total = sizes.map(\.width).reduce(0, +) + gap * CGFloat(sizes.count - 1)
        func y(_ size: CGSize) -> CGFloat { max(area.minY, area.minY + (area.height - size.height) / 2) }
        if total <= area.width {
            var x = area.minX + (area.width - total) / 2
            return sizes.map { size in
                defer { x += size.width + gap }
                return CGPoint(x: x, y: y(size))
            }
        }
        // Overlapping: left edges evenly spread, the last one's right edge
        // on the screen's (or its left edge on the screen's, if wider).
        let span = max(0, area.width - sizes.last!.width)
        let step = sizes.count > 1 ? span / CGFloat(sizes.count - 1) : 0
        return sizes.enumerated().map { i, size in CGPoint(x: area.minX + step * CGFloat(i), y: y(size)) }
    }
}

/// Line up the floating windows of `workspace`, `newest` last. On screen
/// only: a hidden workspace's windows would show.
@MainActor
func alignFloatingWindows(on workspace: Workspace, newest: Window) async {
    guard workspace.isVisible else { return }
    let windows = workspace.floatingWindows.filter { explicitlyFloatingWindowIds.contains($0.windowId) }
    var framed: [(window: Window, rect: Rect)] = []
    for window in windows {
        guard let rect = try? await withAxDeadline(nanoseconds: saveSweepAppDeadline, operation: { try await window.getAxRect() }) ?? nil,
              rect.isPlausibleWindowSize else { continue }
        framed.append((window, rect))
    }
    framed.sort { a, b in
        if a.window === newest || b.window === newest { return b.window === newest }
        return a.rect.minX < b.rect.minX
    }
    let area = workspace.workspaceMonitor.visibleRect
    for (t, origin) in zip(framed, FloatingRow.origins(framed.map(\.rect.size), in: area)) {
        t.window.setAxFrame(origin, nil)
    }
}

extension Window {
    /// Where it is on its monitor as a fraction: where it was before
    /// `hideInCorner` parked it, else from `frame`.
    @MainActor
    func proportionalSpot(frame: Rect?) -> CGPoint? {
        if let hidden = hiddenProportionalSpot { return hidden }
        guard let frame else { return nil }
        let monitor = frame.center.monitorApproximation.rect
        let p = frame.topLeftCorner - monitor.topLeftCorner
        return CGPoint(x: p.x / monitor.width, y: p.y / monitor.height)
    }
}
