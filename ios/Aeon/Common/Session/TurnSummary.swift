import Foundation

/// The end of a turn: what it changed, how it ended, how long it took, what it cost.
struct TurnSummary: Hashable, Sendable, Codable {
    let outcome: Outcome
    let duration: Duration?
    let steps: Int?
    /// What Claude Code counts at the API's prices, for an account that pays them; a subscription
    /// pays nothing per turn, and has `limitShare` instead.
    let costUSD: Double?
    /// How far the turn moved the subscription's five-hour limit, in percent.
    let limitShare: Double?
    /// The files the turn's edits changed.
    var changes: TurnChanges?

    /// How the turn ended: the line's words, mark and color.
    enum Outcome: String, Hashable, Sendable, Codable {
        case done
        /// You stopped it: no error, nor the work done.
        case stopped
        /// Claude took as many steps as the run allows.
        case stepLimit
        case failed

        var isFailure: Bool { self == .stepLimit || self == .failed }
    }

    init(outcome: Outcome, duration: Duration?, steps: Int?, costUSD: Double?, limitShare: Double? = nil, changes: TurnChanges? = nil) {
        self.outcome = outcome
        self.duration = duration
        self.steps = steps
        self.costUSD = costUSD
        self.limitShare = limitShare
        self.changes = changes
    }

    /// The outcome's words, in the language the phone speaks now rather than the one it spoke when
    /// the turn ended: the summary is kept.
    var label: String {
        switch outcome {
        case .done: String(localized: "Done")
        case .stopped: String(localized: "Stopped by you")
        case .stepLimit: String(localized: "Stopped: step limit")
        case .failed: String(localized: "Stopped by an error")
        }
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
struct TurnChanges: Hashable, Sendable, Codable {
    /// The paths, as the calls gave them, in the order first changed.
    let files: [String]
    let diff: DiffStat
}

/// A turn's end as the chat keeps it, beside the transcript, which doesn't have it: it goes after
/// the transcript's lines before `line`, its turn's last records.
struct TurnEnd: Hashable, Sendable, Codable {
    /// The chat message's: the same each time the chat is built, so that the chat keeps its place
    /// when earlier messages go in on top.
    let id: String
    let line: UInt64
    let summary: TurnSummary
}
