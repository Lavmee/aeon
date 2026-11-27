import Foundation

/// A model a run can start with, as Claude Code on the Mac lists it for its own picker. Mirrors
/// `ModelOption` in `proto/src/lib.rs`; encodable too, for the app to keep the Mac's list.
public struct ModelOption: Codable, Sendable, Hashable, Identifiable {
    /// What `claude --model` takes: an alias (`opus`), a full id (`claude-opus-4-6`), or
    /// `default`, the account's default, which a run gets without `--model`.
    public let value: String
    /// `Opus 5.5`; `Default (recommended)` for `default`.
    public let displayName: String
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

    /// The account's default.
    public var isDefault: Bool { value == "default" }

    public init(value: String, displayName: String, description: String = "", resolvedModel: String? = nil,
                effortLevels: [String] = [], defaultEffort: String? = nil, fastMode: Bool = false) {
        self.value = value
        self.displayName = displayName
        self.description = description
        self.resolvedModel = resolvedModel
        self.effortLevels = effortLevels
        self.defaultEffort = defaultEffort
        self.fastMode = fastMode
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        displayName = try c.decode(String.self, forKey: .displayName)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel)
        // A Mac from before effort sends none of these.
        effortLevels = try c.decodeIfPresent([String].self, forKey: .effortLevels) ?? []
        defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
        fastMode = try c.decodeIfPresent(Bool.self, forKey: .fastMode) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case value, description
        case displayName = "display_name"
        case resolvedModel = "resolved_model"
        case effortLevels = "effort_levels"
        case defaultEffort = "default_effort"
        case fastMode = "fast_mode"
    }
}
