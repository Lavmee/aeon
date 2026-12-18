import AeonCore
import Foundation

/// What a run of an agent starts with besides the permission mode: the model, how hard it works,
/// fast mode, and for a model without effort whether it thinks. The one picked last is a new
/// session's, and that of every session where nothing was picked.
struct RunChoice: Hashable, Sendable {
    /// The `--model` value; none for the Mac's default.
    var model: String?
    /// One of the model's effort levels; none for its default, which then follows the model.
    var effort: String?
    /// Fast mode, where the model has it.
    var fast = false
    /// Whether a model without effort thinks.
    var thinking = true

    /// The Mac's default model at its default effort.
    static let standard = RunChoice()

    private static let modelKey = "run.model"
    private static let effortKey = "run.effort"
    private static let fastKey = "run.fast"
    private static let thinkingKey = "run.thinking"

    /// The one picked last, kept between launches.
    static var lastPicked: RunChoice {
        get {
            let defaults = UserDefaults.standard
            return RunChoice(model: defaults.string(forKey: modelKey), effort: defaults.string(forKey: effortKey),
                             fast: defaults.bool(forKey: fastKey), thinking: defaults.object(forKey: thinkingKey) as? Bool ?? true)
        }
        set {
            let defaults = UserDefaults.standard
            defaults.set(newValue.model, forKey: modelKey)
            defaults.set(newValue.effort, forKey: effortKey)
            defaults.set(newValue.fast, forKey: fastKey)
            defaults.set(newValue.thinking, forKey: thinkingKey)
        }
    }

    /// The model as the Mac lists it; none while it hasn't said.
    func option(in models: [ModelOption]) -> ModelOption? {
        guard let model else { return models.first(where: \.isDefault) }
        return models.first { $0.value == model }
    }

    /// The levels of the model; none for one without effort, or one the Mac didn't list.
    func levels(in models: [ModelOption]) -> [String] {
        option(in: models)?.effortLevels ?? []
    }

    /// The level it runs at: the one picked, else the model's default. None without effort.
    func level(in models: [ModelOption]) -> String? {
        guard let option = option(in: models), !option.effortLevels.isEmpty else { return nil }
        if let effort, option.effortLevels.contains(effort) { return effort }
        return option.defaultEffort.flatMap { option.effortLevels.contains($0) ? $0 : nil } ?? option.effortLevels.first
    }

    /// Fast mode on, for a model that has it.
    func isFast(in models: [ModelOption]) -> Bool {
        fast && option(in: models)?.fastMode == true
    }

    /// Another model, as the design has it: the default effort follows it, a level it doesn't
    /// have moves to the nearest it has, and fast mode goes off where it has none.
    func picking(_ value: String?, in models: [ModelOption]) -> RunChoice {
        var next = self
        next.model = value
        let picked = next.option(in: models)
        if let effort, let levels = picked?.effortLevels, !levels.isEmpty, !levels.contains(effort),
           let rank = Effort.rank(effort) {
            next.effort = levels.min { abs((Effort.rank($0) ?? 0) - rank) < abs((Effort.rank($1) ?? 0) - rank) }
        }
        if next.effort == picked?.defaultEffort { next.effort = nil }
        if picked?.fastMode != true { next.fast = false }
        if picked.map({ $0.effortLevels.isEmpty }) == true { next.thinking = true }
        return next
    }

    /// The level picked on the slider: none when it is the model's default, so that it follows
    /// the default of a model picked next.
    func setting(level: String, in models: [ModelOption]) -> RunChoice {
        var next = self
        next.effort = level == option(in: models)?.defaultEffort ? nil : level
        return next
    }

    /// What a run is asked for: the effort only for a model that has it, thinking only for one
    /// that doesn't (or one the Mac didn't list), fast mode only where there is one.
    func request(in models: [ModelOption]) -> (model: String?, effort: String?, thinking: Bool?, fast: Bool?) {
        let hasEffort = !levels(in: models).isEmpty
        return (model, hasEffort ? effort.flatMap { levels(in: models).contains($0) ? $0 : nil } : nil,
                hasEffort ? nil : thinking, isFast(in: models) ? true : nil)
    }
}

/// Effort levels, in order: Claude Code's, and under them the ones other agents' models have, which
/// think a little or not at all.
enum Effort {
    static let all = ["low", "medium", "high", "xhigh", "max"]
    /// Ranked under 0, so that Claude Code's levels keep theirs.
    private static let under = ["off", "minimal"]

    static func rank(_ level: String) -> Int? {
        if let index = under.firstIndex(of: level == "none" ? "off" : level) { return index - under.count }
        return all.firstIndex(of: level)
    }

    static func title(_ level: String) -> String {
        switch level {
        case "none", "off": String(localized: "Thinking Off")
        case "minimal": String(localized: "Minimal")
        case "low": String(localized: "Low")
        case "medium": String(localized: "Medium")
        case "high": String(localized: "High")
        case "xhigh": String(localized: "Extra High")
        case "max": String(localized: "Max")
        default: level
        }
    }
}
