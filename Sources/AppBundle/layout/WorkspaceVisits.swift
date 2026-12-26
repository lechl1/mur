import Common

/// mur — WHERE A WINDOW WAS ON EACH WORKSPACE IT LEFT, read from the grid
/// as it leaves (see AGENTS.md). A move back (`mountWhereItWas`) places it
/// by this first: the arrangement file is saved by a sweep that comes
/// later, or not at all (a sweep whose Claude scan misses its deadline,
/// the startup restore), and a window moved back by it went where an
/// older order said: right of the window it had been left of. The file
/// stays the fallback across a restart.
struct WorkspaceVisits {
    /// Per window, per workspace name: where each window of that workspace
    /// was seen from it (`RelativeOffset`) when it last left.
    private var visits: [WindowId: [String: [WindowId: RelativeOffset]]] = [:]

    /// `windowId` is leaving `workspace`, laid out as `layout`. What it says
    /// of the windows there now replaces what it said before; what it said
    /// of windows not there now stays, as the arrangement keeps it of ghosts.
    mutating func recordLeaving(_ windowId: WindowId, workspace: String, layout: StackingLayout) {
        guard layout.placements[windowId] != nil else { return }
        let grid = layout.usedLanes
            .map { lane in layout.windows(in: lane).filter { layout.placements[$0]?.lane0 == lane } }
            .filter { !$0.isEmpty }
        guard let mine = RelativePosition.offsets(grid)[windowId] else { return }
        visits[windowId, default: [:]][workspace, default: [:]].merge(mine) { _, now in now }
    }

    /// What `windowId` remembers of `workspace`, nil when it never left it.
    func offsets(of windowId: WindowId, on workspace: String) -> [WindowId: RelativeOffset]? {
        visits[windowId]?[workspace]
    }

    /// `windowId` closed: nothing it remembers, nor anything remembered of it.
    mutating func forget(_ windowId: WindowId) {
        visits.removeValue(forKey: windowId)
        for id in visits.keys {
            for ws in visits[id]!.keys { visits[id]![ws]!.removeValue(forKey: windowId) }
        }
    }
}

@MainActor var workspaceVisits = WorkspaceVisits()
