import Foundation

/// mur — TIME AWAY DOESN'T COUNT AGAINST A WINDOW COMING BACK.
///
/// The spans that send a window back to where it was (`ClosedElsewhere`'s
/// 10 minutes, a relaunch's 10 minutes, a fresh launch's 60 seconds) are
/// measured in time the user is at the Mac: not while the screen is locked,
/// the screensaver runs or the displays sleep. depot reinstalled
/// filemanager while the screensaver ran: its process started at 21:13 and
/// its window reached mur at 21:37, after the user was back, every span
/// long gone, so it opened on the focused workspace instead of 6.
struct AwayTime {
    /// Why the user is away now; away while any is.
    private var reasons: Set<AwayReason> = []
    private var awaySince: Date?
    /// Past spells away, oldest first.
    private var spells: [(from: Date, to: Date)] = []
    /// Spells ending earlier than this are forgotten: longer than any span
    /// they could shorten is ever kept.
    static let memory: TimeInterval = 7 * 24 * 3600

    var isAway: Bool { awaySince != nil }

    mutating func note(_ reason: AwayReason, away: Bool, at now: Date = .now) {
        if away { reasons.insert(reason) } else { reasons.remove(reason) }
        if !reasons.isEmpty, awaySince == nil {
            awaySince = now
        } else if reasons.isEmpty, let since = awaySince {
            awaySince = nil
            if since < now { spells.append((since, now)) }
            spells.removeAll { now.timeIntervalSince($0.to) > Self.memory }
        }
    }

    /// The time from `start` to `now` the user was at the Mac.
    func presentTime(from start: Date, to now: Date = .now) -> TimeInterval {
        guard start < now else { return now.timeIntervalSince(start) }
        var away: TimeInterval = 0
        for spell in spells + (awaySince.map { [($0, now)] } ?? []) {
            let from = max(spell.from, start), to = min(spell.to, now)
            if from < to { away += to.timeIntervalSince(from) }
        }
        return now.timeIntervalSince(start) - away
    }
}

/// What took the user away.
enum AwayReason: Sendable, Hashable {
    case screenLocked
    case screensaver
    case displaysAsleep
}

@MainActor var awayTime = AwayTime()
