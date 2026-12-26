import AppKit
import Common

// mur — A MOVED WINDOW KEEPS ITS SIZE (see AGENTS.md). The grid stores
// fractions, which mean different sizes on different screens and in strips
// of different widths, so these helpers convert through the window's
// rendered rect: what the user saw is what it keeps.

/// Inner gap of `workspace`'s grid (the same one `resolveRect` is given).
@MainActor
func gridInnerGap(_ workspace: Workspace) -> CGFloat {
    CGFloat(ResolvedGaps(gaps: config.gaps, monitor: workspace.workspaceMonitor)
        .inner.get(workspace.stackingLayout.shape.orientation == .landscape ? .v : .h))
}

/// The length of `workspace`'s lane axis (width in landscape, height in
/// portrait) and the gap between its columns.
@MainActor
func laneAxis(of workspace: Workspace) -> (full: CGFloat, innerGap: CGFloat) {
    let avail = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
    let full = workspace.stackingLayout.shape.orientation == .landscape ? avail.width : avail.height
    return (full, gridInnerGap(workspace))
}

/// Where `window` renders in `workspace`'s grid; nil when it has no cell.
/// Read from the grid, not `lastAppliedLayoutPhysicalRect`, which a mouse
/// drag clears.
@MainActor
func gridRect(of window: Window, in workspace: Workspace) -> Rect? {
    guard workspace.stackingLayout.placements[window.windowId] != nil else { return nil }
    return workspace.stackingLayout.resolveRect(
        for: window.windowId,
        in: workspace.workspaceMonitor.visibleRectPaddedByOuterGaps,
        innerGap: gridInnerGap(workspace),
    ) ?? window.lastAppliedLayoutPhysicalRect
}

/// mur — A WINDOW MOVED TO ANOTHER WORKSPACE GETS A COLUMN OF ITS OWN AT ITS
/// OLD WIDTH, the other columns shrinking in proportion as far as needed
/// (rows instead of columns in portrait). The width is kept in points, so it
/// survives a move to a monitor of another size. `entry` is where it comes
/// in (a drop point, the edge a `stacking-move` crosses): the column goes
/// there; nil appends it. Without `sourceRect` (it had no cell) it opens at
/// the default column width.
@MainActor
func mountInOwnColumn(_ window: Window, in dest: Workspace, keeping sourceRect: Rect?, entry: CGPoint?) {
    let layout = dest.stackingLayout
    let avail = dest.workspaceMonitor.visibleRectPaddedByOuterGaps
    let landscape = layout.shape.orientation == .landscape
    let axis = landscape ? avail.width : avail.height
    let width: CGFloat = if let sourceRect, axis > 0 {
        (landscape ? sourceRect.width : sourceRect.height) / axis
    } else {
        StackingLayout.defaultColumnWidth
    }
    let lane = entry.map { layout.laneInsertionIndex(at: $0, in: avail, innerGap: gridInnerGap(dest)) }
        ?? ((layout.usedLanes.last ?? -1) + 1)
    layout.placeInOwnLane(window.windowId, at: lane, width: width)
}

/// mur — A WINDOW MOVED BACK TO A WORKSPACE IT HAS BEEN ON GOES WHERE IT
/// WAS AMONG ITS WINDOWS (see AGENTS.md): what it saw of them as it left
/// (`WorkspaceVisits`), else what the arrangement keeps of it there
/// (`ArrangedWindow.away`, across a restart), and the spot all of them
/// agree on wins (`StackingLayout.relativeSpot`). A row of
/// its old column takes an equal share of it; a column of its own keeps
/// the size the window has (`mountInOwnColumn`'s rule). `false` when the
/// workspace has no record of it or none of the windows it remembers is
/// there: the caller places it as before.
@MainActor
func mountWhereItWas(_ window: Window, in dest: Workspace, keeping sourceRect: Rect?) -> Bool {
    let layout = dest.stackingLayout
    guard layout.placements[window.windowId] == nil else { return false }
    // The grid as it left wins over the file; the file adds the windows
    // that grid didn't have.
    var offsets = arrangementStore.relativeOfWindow(
        window.windowId, pid: (window as? MacWindow)?.macApp.pid, on: dest.name,
        isPlaced: { layout.placements[$0] != nil },
    ) ?? [:]
    for (id, offset) in workspaceVisits.offsets(of: window.windowId, on: dest.name) ?? [:] { offsets[id] = offset }
    guard let spot = layout.relativeSpot(offsets) else { return false }
    switch spot {
        case .row(let lane, let slot):
            layout.place(window.windowId, at: .single(lane: lane, slot: slot))
            if let span = layout.placements[window.windowId] {
                layout.keepSlotShare(1 / CGFloat(layout.slotCount(in: span.lane0)), lane: span.lane0, slot: span.slot0)
            }
        case .ownLane(let lane):
            let avail = dest.workspaceMonitor.visibleRectPaddedByOuterGaps
            let landscape = layout.shape.orientation == .landscape
            let axis = landscape ? avail.width : avail.height
            let width: CGFloat = if let sourceRect, axis > 0 {
                (landscape ? sourceRect.width : sourceRect.height) / axis
            } else {
                StackingLayout.defaultColumnWidth
            }
            layout.placeInOwnLane(window.windowId, at: lane, width: width)
    }
    return true
}

/// mur — a window extracted into a new column of the same workspace keeps
/// the width it rendered at; the other columns shrink to make room.
@MainActor
func keepColumnWidth(of window: Window, in workspace: Workspace, sourceRect: Rect?) {
    let layout = workspace.stackingLayout
    guard let sourceRect, let span = layout.placements[window.windowId] else { return }
    let avail = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
    let landscape = layout.shape.orientation == .landscape
    let axis = landscape ? avail.width : avail.height
    guard axis > 0 else { return }
    layout.keepLaneWidth((landscape ? sourceRect.width : sourceRect.height) / axis, lane: span.lane0)
}

/// mur — a window moved into another column meets it halfway: its row takes
/// the height halfway between the one it rendered at and an equal share of
/// the column (`halfwayRowShare`; widths in portrait).
@MainActor
func keepRowHeight(of window: Window, in workspace: Workspace, sourceRect: Rect?) {
    let layout = workspace.stackingLayout
    guard let sourceRect, let span = layout.placements[window.windowId] else { return }
    let avail = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
    let landscape = layout.shape.orientation == .landscape
    let axis = landscape ? avail.height : avail.width
    guard axis > 0 else { return }
    let own = (landscape ? sourceRect.height : sourceRect.width) / axis
    let rows = layout.slotCount(in: span.lane0)
    layout.keepSlotShare(halfwayRowShare(window: own, rows: rows), lane: span.lane0, slot: span.slot0)
}

/// The share of a column a window joining it as one of `rows` rows takes:
/// halfway between its own `window` share (the height it had, as a fraction
/// of the column) and an equal share. A window that filled its old column
/// doesn't squash its new mates, and a short one isn't blown up to an equal
/// share.
func halfwayRowShare(window: CGFloat, rows: Int) -> CGFloat {
    guard rows >= 1 else { return window }
    return (window + 1 / CGFloat(rows)) / 2
}

/// mur — A WINDOW MOVED BACK INTO A COLUMN OF ITS OWN GETS BACK THE SIZE IT
/// HAD WHEN THE USER STARTED MOVING IT (see AGENTS.md). One window is
/// remembered at a time: the first move of a window records the size it
/// rendered at, its later moves keep that size (joining another column as a
/// row narrows it to that column, and it must not come out at that width),
/// and another window's move replaces it. A resize forgets it: the user has
/// chosen new sizes.
struct MoveSizeMemory {
    private(set) var windowId: WindowId? = nil
    private(set) var size: CGSize? = nil

    /// `windowId` starts a move, rendered at `renderedSize` (nil: no cell).
    /// Returns the size to give it back when it ends up alone in a column.
    mutating func startMove(_ windowId: WindowId, renderedSize: CGSize?) -> CGSize? {
        if windowId != self.windowId || size == nil {
            self.windowId = windowId
            size = renderedSize
        }
        return size
    }

    mutating func forget() {
        windowId = nil
        size = nil
    }
}

@MainActor var moveSizeMemory = MoveSizeMemory()

/// Records the start of a user move of `window`, currently rendered at
/// `rect`, and returns the rect to keep when it lands in a column of its own:
/// `rect` resized to the remembered size, about the same centre (the centre
/// still decides where it enters).
@MainActor
func startMove(of window: Window, renderedAt rect: Rect?) -> Rect? {
    joinedColumnMemory.startMove(window.windowId)
    let size = moveSizeMemory.startMove(window.windowId, renderedSize: rect.map { CGSize(width: $0.width, height: $0.height) })
    guard let rect, let size else { return rect }
    let center = rect.center
    return Rect(
        topLeftX: center.x - size.width / 2,
        topLeftY: center.y - size.height / 2,
        width: size.width,
        height: size.height,
    )
}

/// mur — A WINDOW JOINING ANOTHER COLUMN MEETS IT HALFWAY, FOR NOW (see
/// AGENTS.md). The column it joins as a row takes the width halfway between
/// its own and the window's (rows in portrait: the height), and the column's
/// old width is remembered. If the same window moves on into another column,
/// another workspace or a column of its own, the column it leaves gets that
/// width back. Otherwise the halfway width is final: another window's move or
/// a resize forgets it. One column is remembered at a time, by the windows
/// it held (indices are rewritten by every compaction).
struct JoinedColumnMemory {
    struct Entry: Equatable {
        /// The window that joined the column.
        let windowId: WindowId
        let workspace: String
        /// The column's windows before it joined.
        let mates: [WindowId]
        /// The column's rendered width then, a fraction of the lane axis.
        let width: CGFloat
        /// The other columns then (not the joining window's own), by a
        /// window in each, at their rendered widths. They may have grown
        /// since (the window's old column emptied and they filled its
        /// room), and the column grows back with them.
        var others: [WindowId: CGFloat] = [:]
    }

    private(set) var entry: Entry? = nil

    mutating func joined(_ entry: Entry) { self.entry = entry }

    /// `windowId` starts a move: another window's move makes the halfway
    /// width final.
    mutating func startMove(_ windowId: WindowId) {
        if entry?.windowId != windowId { entry = nil }
    }

    mutating func forget() { entry = nil }
}

@MainActor var joinedColumnMemory = JoinedColumnMemory()

/// The width halfway between a column's and a window's, both fractions of
/// the lane axis.
func halfwayWidth(column: CGFloat, window: CGFloat) -> CGFloat {
    (column + window) / 2
}

/// The rendered width of the column holding `windowId` in `workspace`, as a
/// fraction of the lane axis (height in portrait). nil without a cell.
@MainActor
func renderedColumnFraction(of windowId: WindowId, in workspace: Workspace) -> CGFloat? {
    let layout = workspace.stackingLayout
    guard let span = layout.placements[windowId] else { return nil }
    let used = layout.usedLanes
    guard let idx = used.firstIndex(of: span.lane0) else { return nil }
    let avail = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
    let axis = layout.shape.orientation == .landscape ? avail.width : avail.height
    guard axis > 0 else { return nil }
    let extents = layout.laneExtents(used: used, laneAxisFull: axis, innerGap: gridInnerGap(workspace)).extents
    return extents[idx] / axis
}

/// A column `window` is about to join: its windows and rendered width,
/// read before the move rewrites the grid.
struct JoinedColumn {
    let mates: [WindowId]
    let width: CGFloat
    /// See `JoinedColumnMemory.Entry.others`.
    var others: [WindowId: CGFloat] = [:]
}

@MainActor
func columnAboutToBeJoined(lane: Int, in workspace: Workspace, by window: Window) -> JoinedColumn? {
    let mates = workspace.stackingLayout.windows(in: lane).filter { $0 != window.windowId }
    guard let first = mates.first, let width = renderedColumnFraction(of: first, in: workspace) else { return nil }
    let layout = workspace.stackingLayout
    let own = layout.placements[window.windowId]?.lane0
    var others: [WindowId: CGFloat] = [:]
    for l in layout.usedLanes where l != lane && l != own {
        if let id = layout.windows(in: l).first, let w = renderedColumnFraction(of: id, in: workspace) { others[id] = w }
    }
    return JoinedColumn(mates: mates, width: width, others: others)
}

/// `window` has joined `column` as a row: the column takes the width halfway
/// between its own and the window's `windowRect` (the size it had when this
/// run of moves began), and its old width is remembered for
/// `restoreColumnLeft`.
@MainActor
func meetHalfway(_ window: Window, joined column: JoinedColumn?, in workspace: Workspace, windowRect: Rect?) {
    let layout = workspace.stackingLayout
    guard let column, let windowRect, let span = layout.placements[window.windowId] else { return }
    let avail = workspace.workspaceMonitor.visibleRectPaddedByOuterGaps
    let landscape = layout.shape.orientation == .landscape
    let axis = landscape ? avail.width : avail.height
    guard axis > 0 else { return }
    let own = (landscape ? windowRect.width : windowRect.height) / axis
    layout.keepLaneWidth(halfwayWidth(column: column.width, window: own), lane: span.lane0)
    joinedColumnMemory.joined(.init(
        windowId: window.windowId, workspace: workspace.name, mates: column.mates, width: column.width,
        others: column.others,
    ))
}

/// After a move of `window`: if it has left the column it joined halfway
/// (another column, another workspace, a column of its own), that column
/// gets its old width back. A move within the column (a row swap) keeps
/// the memory.
@MainActor
func restoreColumnLeft(by window: Window) {
    guard let entry = joinedColumnMemory.entry, entry.windowId == window.windowId else { return }
    let layout = Workspace.get(byName: entry.workspace).stackingLayout
    guard let lane = entry.mates.lazy.compactMap({ layout.placements[$0] }).first?.lane0 else {
        joinedColumnMemory.forget() // the column is gone
        return
    }
    if let mine = layout.placements[window.windowId], mine.lane0 <= lane, lane <= mine.lane1 { return }
    joinedColumnMemory.forget()
    // Back to its old width beside the others, grown as they have grown.
    let ws = Workspace.get(byName: entry.workspace)
    var then: CGFloat = 0
    var now: CGFloat = 0
    for (id, w) in entry.others {
        guard let span = layout.placements[id], span.lane0 != lane,
              let current = renderedColumnFraction(of: id, in: ws) else { continue }
        then += w
        now += current
    }
    let scale = then > 0 && now > 0 ? now / then : 1
    layout.keepLaneWidth(entry.width * scale, lane: lane)
}

/// mur — WHERE A WINDOW MOVED TO ANOTHER WORKSPACE LANDS (see AGENTS.md).
/// Its column and row there, counted among the used ones, and how many
/// columns its workspace had. Rows and columns swap in portrait: these are
/// lanes and slots.
struct MoveOrigin: Equatable {
    let column: Int
    let columns: Int
    let row: Int
}

/// Read before the window leaves `layout`.
func moveOrigin(of windowId: WindowId, in layout: StackingLayout) -> MoveOrigin? {
    guard let span = layout.placements[windowId] else { return nil }
    let used = layout.usedLanes
    guard let column = used.firstIndex(of: span.lane0) else { return nil }
    let row = layout.windows(in: span.lane0).firstIndex(of: windowId) ?? span.slot0
    return MoveOrigin(column: column, columns: used.count, row: row)
}

enum MoveLanding: Equatable {
    /// A column of its own after the others (a row below them in portrait).
    case ownColumn
    /// A row of the used lane `lane`, inserted at `slot`.
    case row(lane: Int, slot: Int)
}

/// `new` is within `tolerance` (0.25 = ±25%) of `old`.
func isWithinTolerance(_ new: CGFloat, of old: CGFloat, _ tolerance: CGFloat) -> Bool {
    old > 0 && abs(new - old) <= old * tolerance
}

/// The row a window from row `row` takes in a column of `rows` rows: below
/// the one at its index, or after the last one.
func rowInsertionSlot(row: Int, rows: Int) -> Int { min(row + 1, rows) }

/// A window that was in column `origin.column` of `origin.columns` joins the
/// column at the same index on `dest` as a row, if `dest` has as many
/// columns and the window's cell there (the column's width, an equal share
/// of its height) is within `tolerance` of `windowSize` on both axes. Else
/// it gets a column of its own. `windowSize` is along the lane axis, then
/// the slot axis (width, height in landscape).
@MainActor
func landingOfMovedWindow(
    origin: MoveOrigin,
    windowSize: (lane: CGFloat, slot: CGFloat),
    in dest: Workspace,
    tolerance: CGFloat,
) -> MoveLanding {
    let layout = dest.stackingLayout
    let used = layout.usedLanes
    guard used.count == origin.columns, origin.column < used.count else { return .ownColumn }
    let lane = used[origin.column]
    let avail = dest.workspaceMonitor.visibleRectPaddedByOuterGaps
    let landscape = layout.shape.orientation == .landscape
    let gap = gridInnerGap(dest)
    let extents = layout.laneExtents(used: used, laneAxisFull: landscape ? avail.width : avail.height, innerGap: gap).extents
    let rows = layout.slotCount(in: lane)
    let slotAxis = landscape ? avail.height : avail.width
    let rowExtent = (slotAxis - CGFloat(rows) * gap) / CGFloat(rows + 1)
    guard isWithinTolerance(extents[origin.column], of: windowSize.lane, tolerance),
          isWithinTolerance(rowExtent, of: windowSize.slot, tolerance)
    else { return .ownColumn }
    return .row(lane: lane, slot: rowInsertionSlot(row: origin.row, rows: rows))
}

/// Mounts a window moved to `dest` from `origin` (see `landingOfMovedWindow`).
/// Without an origin or a source rect it gets a column of its own.
@MainActor
func mountMovedWindow(_ window: Window, in dest: Workspace, from origin: MoveOrigin?, keeping sourceRect: Rect?) {
    let landscape = dest.stackingLayout.shape.orientation == .landscape
    let landing: MoveLanding = if let origin, let sourceRect {
        landingOfMovedWindow(
            origin: origin,
            windowSize: landscape ? (sourceRect.width, sourceRect.height) : (sourceRect.height, sourceRect.width),
            in: dest,
            tolerance: CGFloat(max(0, config.moveToWorkspaceSizeTolerance)) / 100,
        )
    } else {
        .ownColumn
    }
    switch landing {
        case .ownColumn:
            mountInOwnColumn(window, in: dest, keeping: sourceRect, entry: nil)
        case .row(let lane, let slot):
            let layout = dest.stackingLayout
            layout.place(window.windowId, at: .single(lane: lane, slot: slot))
            // An equal share, whatever weight its new row started with.
            if let span = layout.placements[window.windowId] {
                layout.keepSlotShare(1 / CGFloat(layout.slotCount(in: span.lane0)), lane: span.lane0, slot: span.slot0)
            }
    }
}
