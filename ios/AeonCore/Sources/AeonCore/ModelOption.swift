import Foundation

/// A model a run can start with, as Claude Code on the Mac lists it for its own picker. Mirrors
/// `ModelOption` in `proto/src/lib.rs`; encodable too, for the app to keep the Mac's list.
public struct ModelOption: Codable, Sendable, Hashable, Identifiable {
    /// What the agent takes: for Claude Code, what `claude --model` takes: an alias (`opus`), a
    /// full id (`claude-opus-4-6`), or `default`.
    public let value: String
    /// It stands for the account's default, which a run gets without `model`.
    public let isDefault: Bool
    /// The agent's picker keeps it under "More models", past the ones it shows first.
    public let more: Bool
    /// `Opus 5.5`; `Default (recommended)` for `default`.
    public let displayName: String
    /// The name without its maker's, where there is little room (a chip): `V4-Pro` for
    /// `DeepSeek-V4-Pro`. None when it is the display name.
    public let shortName: String?
    /// Claude Code's line on what it is good for.
    public let description: String
    /// The model the value stands for now (`claude-opus-5-5`): which one the default is.
    public let resolvedModel: String?
    /// The effort levels it takes, from `low` to `max`; none for a model without effort, whose
    /// thinking is only on or off.
    public let effortLevels: [String]
    /// The level a run gets without `effort`: the model's own, or the one set for it on the Mac.
    public let defaultEffort: String?
    /// Whether it has fast mode.
    public let fastMode: Bool

    public var id: String { value }

    public init(value: String, displayName: String, shortName: String? = nil, isDefault: Bool = false, more: Bool = false,
                description: String = "", resolvedModel: String? = nil, effortLevels: [String] = [], defaultEffort: String? = nil,
                fastMode: Bool = false) {
        self.value = value
        self.isDefault = isDefault
        self.more = more
        self.displayName = displayName
        self.shortName = shortName
        self.description = description
        self.resolvedModel = resolvedModel
        self.effortLevels = effortLevels
        self.defaultEffort = defaultEffort
        self.fastMode = fastMode
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        more = try c.decodeIfPresent(Bool.self, forKey: .more) ?? false
        displayName = try c.decode(String.self, forKey: .displayName)
        shortName = try c.decodeIfPresent(String.self, forKey: .shortName)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel)
        // A Mac from before effort sends none of these.
        effortLevels = try c.decodeIfPresent([String].self, forKey: .effortLevels) ?? []
        defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
        fastMode = try c.decodeIfPresent(Bool.self, forKey: .fastMode) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case value, description, more
        case isDefault = "is_default"
        case displayName = "display_name"
        case shortName = "short_name"
        case resolvedModel = "resolved_model"
        case effortLevels = "effort_levels"
        case defaultEffort = "default_effort"
        case fastMode = "fast_mode"
    }
}
