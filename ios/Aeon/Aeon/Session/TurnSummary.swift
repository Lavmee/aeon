import Foundation

/// The end of a turn: what it changed, how it ended, how long it took, what it cost.
struct TurnSummary: Hashable, Sendable {
    let succeeded: Bool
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

    init(succeeded: Bool, label: String, duration: Duration?, steps: Int?, costUSD: Double?, limitShare: Double? = nil,
         changes: TurnChanges? = nil) {
        self.succeeded = succeeded
        self.label = label
        self.duration = duration
        self.steps = steps
        self.costUSD = costUSD
        self.limitShare = limitShare
        self.changes = changes
    }

    /// `Готово за 1 мин 48 с · 3% лимита`, `Остановлено с ошибкой · 12 с`.
    var text: String {
        let time = duration?.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        var parts: [String] = []
        if succeeded {
            parts.append(time.map { "\(label) за \($0)" } ?? label)
        } else {
            parts.append(label)
            if let time { parts.append(time) }
        }
        if let limitShare {
            // A short turn moves it by less than a percent: a tenth then, rather than nothing.
            let digits = limitShare < 1 ? 1 : 0
            parts.append(limitShare.formatted(.number.precision(.fractionLength(digits))) + "% лимита")
        } else if let costUSD, costUSD > 0 {
            parts.append(costUSD.formatted(.number.precision(.fractionLength(2))) + " $")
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
