import AppKit
import Common

/// mur — A WINDOW CLOSED ON A WORKSPACE THE USER ISN'T ON COMES BACK THERE.
///
/// The user closes windows where they are. A window that goes away on
/// another workspace was closed by something else: an app restarting, an
/// update (depot), a script. When a window with the same title opens again
/// within `span`, on the workspace the user is on, it goes straight back to
/// the workspace it closed on. Only the title counts, not the app: an
/// update can change the bundle id (a renamed or re-signed build).
/// `RelaunchedApps` covers the same app reopening by its ghost; this covers
/// any app, by the window closing.
@MainActor
struct ClosedElsewhere {
    /// Long enough for a quit, a reinstall and a reopen.
    static let span: TimeInterval = 600

    struct Entry: Equatable {
        let title: String
        let workspace: String
        let at: Date
    }

    private(set) var entries: [Entry] = []

    /// A window titled `title` closed on `workspace`, which wasn't the one
    /// the user is on. An empty title names nothing.
    mutating func noteClosed(title: String, workspace: String, at now: Date = .now) {
        guard let title = normalizedSessionTitle(title) else { return }
        entries.removeAll { now.timeIntervalSince($0.at) > Self.span }
        entries.append(Entry(title: title, workspace: workspace, at: now))
    }

    /// The workspace a window titled `title` closed on within `span`, the
    /// latest such close. Taken: a second window with that title stays
    /// where it opens.
    mutating func take(title: String, at now: Date = .now) -> String? {
        guard let title = normalizedSessionTitle(title) else { return nil }
        entries.removeAll { now.timeIntervalSince($0.at) > Self.span }
        guard let i = entries.lastIndex(where: { $0.title == title }) else { return nil }
        return entries.remove(at: i).workspace
    }
}

@MainActor var closedElsewhere = ClosedElsewhere()

/// The last title read for each window: a closed window can't be asked.
/// Written at registration and on every state save
/// (`persistWindowStateNow` reads every tiled window's title).
@MainActor var lastKnownWindowTitles: [WindowId: String] = [:]
