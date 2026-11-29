import Foundation

/// The end of a turn: what it changed, how it ended, how long it took, what it cost.
struct TurnSummary: Hashable, Sendable {
    let outcome: Outcome
    let label: String
    let duration: Duration?
    let steps: Int?
    /// What Claude Code counts at the API's prices, for an account that pays them; a subscription
    /// pays nothing per turn, and has `limitShare` instead.
    let costUSD: Double?
    /// How far the turn moved the subscription's five-hour limit, in percent.
    let limitShare: Double?
    /// The files the turn's edits changed.
    var changes: TurnChanges?

    /// How the turn ended: the line's mark and color.
    enum Outcome: Hashable, Sendable {
        case done
        /// You stopped it: no error, nor the work done.
        case stopped
        case failed
    }

    init(outcome: Outcome, label: String, duration: Duration?, steps: Int?, costUSD: Double?, limitShare: Double? = nil,
         changes: TurnChanges? = nil) {
        self.outcome = outcome
        self.label = label
        self.duration = duration
        self.steps = steps
        self.costUSD = costUSD
        self.limitShare = limitShare
        self.changes = changes
    }

    /// `Done in 1 min, 48 sec · 3% of limit`, `Stopped by an error · 12 sec`.
    var text: String {
        let time = duration?.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        var parts: [String] = []
        if outcome == .done {
            parts.append(time.map { String(localized: "\(label) in \($0)") } ?? label)
        } else {
            parts.append(label)
            if let time { parts.append(time) }
        }
        if let limitShare {
            // A short turn moves it by less than a percent: a tenth then, rather than nothing.
            let digits = limitShare < 1 ? 1 : 0
            let share = limitShare.formatted(.number.precision(.fractionLength(digits)))
            parts.append(String(localized: "\(share)% of limit"))
        } else if let costUSD, costUSD > 0 {
            // As the locale writes dollars: `$1.23`, `1,23 $`.
            parts.append(costUSD.formatted(.currency(code: "USD")))
        }
        return parts.joined(separator: " · ")
    }
}

/// What a turn's edits changed.
struct TurnChanges: Hashable, Sendable {
    /// The paths, as the calls gave them, in the order first changed.
    let files: [String]
    let diff: DiffStat
}
