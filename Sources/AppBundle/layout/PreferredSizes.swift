import AppKit
import Common
import Foundation

/// mur — PREFERRED SIZES PER LAYOUT SHAPE.
///
/// The sizes the user picks by resizing (keys or mouse) are remembered for
/// the workspace's SHAPE: its orientation, how many columns it has, and how
/// many rows each column holds, in order (in portrait: rows, then the
/// columns within each row — the same lanes and slots). When a workspace
/// changes to a shape that has a preference (a window opens, closes or
/// moves), the layout pass gives it those sizes back, over the default
/// width rules (fit-or-center, fill on close, halfway, equal share). A
/// shape the user never resized keeps the default rules.
///
/// Sizes are the stored weights: each column's absolute width (so a
/// centred strip comes back centred) and each column's row weights.
/// Applied only on a CHANGE of shape, never while it holds, so a resize in
/// progress is never fought; and never on a workspace's first layout or
/// during the startup restore, which give the saved arrangement its widths.
/// A workspace that empties keeps its last shape, so the next window
/// opening there changes it and gets the one-column preference.

/// The shape a preference is kept for, e.g. `landscape:1,2`.
struct LayoutSignature: Hashable, Codable {
    let orientation: LayoutOrientation
    /// Row count of each used column, left to right (in portrait: column
    /// count of each used row, top to bottom).
    let slotCounts: [Int]

    var key: String { "\(orientation.rawValue):" + slotCounts.map(String.init).joined(separator: ",") }
}

/// The sizes of one shape: per used column, its width and its row weights.
struct PreferredSize: Codable, Equatable {
    let widths: [CGFloat]
    let heights: [[CGFloat]]
}

extension StackingLayout {
    /// This layout's shape, nil without windows.
    var signature: LayoutSignature? {
        let used = usedLanes
        guard !used.isEmpty else { return nil }
        return LayoutSignature(orientation: shape.orientation, slotCounts: used.map { slotCount(in: $0) })
    }

    /// The current sizes, in the order of `signature`.
    var currentSizes: PreferredSize {
        let used = usedLanes
        return PreferredSize(
            widths: used.map { laneWeight(lane: $0) },
            heights: used.map { lane in (0 ..< slotCount(in: lane)).map { slotWeight(lane: lane, slot: $0) } },
        )
    }

    /// Give the used columns `sizes`, which must be of this shape.
    func apply(_ sizes: PreferredSize) {
        let used = usedLanes
        guard sizes.widths.count == used.count, sizes.heights.count == used.count else { return }
        var weights: [CGFloat] = (0 ..< shape.lanes).map { laneWeight(lane: $0) }
        for (i, lane) in used.enumerated() {
            weights[lane] = sizes.widths[i]
            if sizes.heights[i].count == slotCount(in: lane), sizes.heights[i].count > 1 {
                setSlotWeights(lane: lane, weights: sizes.heights[i])
            }
        }
        setLaneWeights(weights)
    }
}

@MainActor let preferredSizeStore = PreferredSizeStore()

@MainActor
final class PreferredSizeStore {
    private(set) var byKey: [String: PreferredSize] = [:]
    private let url: URL
    /// The shape each workspace had at its last layout, to see it change.
    private var lastSignature: [String: LayoutSignature] = [:]
    private var pendingSave: Task<Void, Never>?

    init(url: URL = PreferredSizeStore.defaultURL()) {
        self.url = url
        load()
    }

    static func defaultURL() -> URL {
        // Tests resize and must neither read nor write the user's own.
        if isUnitTest {
            return FileManager.default.temporaryDirectory.appendingPathComponent("mur-preferred-sizes-tests.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mur", isDirectory: true)
            .appendingPathComponent("preferred-sizes.json")
    }

    /// The user resized `layout`: these are its shape's sizes now.
    func learn(_ layout: StackingLayout) {
        guard let sig = layout.signature else { return }
        byKey[sig.key] = layout.currentSizes
        // A mouse resize learns on every event: write once it pauses.
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled { self?.save() }
        }
    }

    /// The layout pass of `workspace`: if its shape changed since the last
    /// one and the new shape has a preference, give it those sizes. Returns
    /// whether it did. `allowed` false (startup restore, a mouse resize)
    /// only records the shape.
    @discardableResult
    func layoutWillResolve(_ layout: StackingLayout, workspace: String, allowed: Bool) -> Bool {
        // An emptied workspace keeps its last shape: the window opening
        // there next is a change of shape like any other.
        guard let sig = layout.signature else { return false }
        let previous = lastSignature[workspace]
        lastSignature[workspace] = sig
        guard allowed, let previous, previous != sig, let sizes = byKey[sig.key] else { return false }
        layout.apply(sizes)
        return true
    }

    /// Write a save still waiting for its debounce now: mur is quitting,
    /// and the waiting task would die with it, losing the last resize.
    func flush() {
        guard let pending = pendingSave else { return }
        pending.cancel()
        pendingSave = nil
        save()
    }

    /// Tests: start every test with no preference.
    func forgetAll() {
        byKey = [:]
        lastSignature = [:]
        pendingSave?.cancel()
    }

    func load() {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: PreferredSize].self, from: data) else { return }
        byKey = decoded
    }

    func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(byKey) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
