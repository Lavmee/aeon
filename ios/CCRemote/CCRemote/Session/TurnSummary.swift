import Foundation

/// The end of a turn: what it changed, how it ended, how long it took, what it cost.
struct TurnSummary: Hashable, Sendable {
    let succeeded: Bool
    let label: String
    let duration: Duration?
    let steps: Int?
    let costUSD: Double?
    /// The files the turn's edits changed.
    var changes: TurnChanges?

    init(succeeded: Bool, label: String, duration: Duration?, steps: Int?, costUSD: Double?, changes: TurnChanges? = nil) {
        self.succeeded = succeeded
        self.label = label
        self.duration = duration
        self.steps = steps
        self.costUSD = costUSD
        self.changes = changes
    }

    /// `Готово за 1 мин 48 с · 0,38 $`, `Остановлено с ошибкой · 12 с`.
    var text: String {
        let time = duration?.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        var parts: [String] = []
        if succeeded {
            parts.append(time.map { "\(label) за \($0)" } ?? label)
        } else {
            parts.append(label)
            if let time { parts.append(time) }
        }
        if let costUSD, costUSD > 0 {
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
