import Foundation

/// An agent the Mac serves sessions of, with its permission modes. Mirrors `AgentInfo` in
/// `proto/src/agent.rs`. A session or request that names no agent is the Mac's first one's.
public struct AgentInfo: Codable, Sendable, Hashable, Identifiable {
    /// What sessions and requests name it by: `claude`.
    public let id: String
    /// What the app calls it: `Claude`.
    public let name: String
    /// The product it comes in, which tags and tabs name where the texts name the agent:
    /// `Claude Code`. None when it is the agent's name.
    public let product: String?
    /// The product's name where there is room only for a few letters: `CC`.
    public let short: String?
    /// Its permission modes, in the order its own menu lists them.
    public let modes: [AgentMode]
    /// A session open in the agent's own window can be put in a mode of higher rank from here;
    /// otherwise only in a lower one, and a higher one is picked at the Mac.
    public let raisesOpen: Bool
    /// Its sessions run in workspaces of its own rather than in any folder, and the apps call them
    /// so where they would say folders.
    public let workspaces: Bool
    /// The mode a new session starts in when it names none, as the agent is set up; none when the
    /// agent doesn't say.
    public let defaultMode: String?

    /// What the apps call the agent of a session or request that names none, until the Mac has
    /// listed its agents: Claude Code is every daemon's first.
    public static let firstName = "Claude"
    /// What tags call it then.
    public static let firstProduct = "Claude Code"

    public init(
        id: String, name: String, product: String? = nil, short: String? = nil, modes: [AgentMode],
        raisesOpen: Bool = false, workspaces: Bool = false, defaultMode: String? = nil
    ) {
        self.id = id
        self.name = name
        self.product = product
        self.short = short
        self.modes = modes
        self.raisesOpen = raisesOpen
        self.workspaces = workspaces
        self.defaultMode = defaultMode
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        product = try c.decodeIfPresent(String.self, forKey: .product)
        short = try c.decodeIfPresent(String.self, forKey: .short)
        modes = try c.decodeIfPresent([AgentMode].self, forKey: .modes) ?? []
        raisesOpen = try c.decodeIfPresent(Bool.self, forKey: .raisesOpen) ?? false
        workspaces = try c.decodeIfPresent(Bool.self, forKey: .workspaces) ?? false
        defaultMode = try c.decodeIfPresent(String.self, forKey: .defaultMode)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, product, short, modes, workspaces
        case raisesOpen = "raises_open"
        case defaultMode = "default_mode"
    }

    /// What tags and tabs call it: its product, or its own name.
    public var productName: String { product ?? name }

    /// A few letters for it where there is no room for its name: its own, or its product's
    /// initials.
    public var shortName: String {
        short ?? String(productName.split(separator: " ").compactMap(\.first)).uppercased()
    }

    /// The modes the app offers to pick, in the agent's order.
    public var offeredModes: [AgentMode] {
        modes.filter(\.offered)
    }

    public func mode(_ id: String?) -> AgentMode? {
        modes.first { $0.id == id }
    }

    /// The agent's mode of this kind, as it names it: the one a run asks for by what it does.
    public func mode(of kind: AgentMode.Kind) -> AgentMode? {
        modes.first { $0.kind == kind }
    }

    /// Whether a session open in the agent's own window may go from mode `current` to `next` from
    /// here: lower always, higher only where the agent lets it; neither for a mode outside the
    /// order.
    public func canMoveOpen(from current: String, to next: String) -> Bool {
        guard let from = mode(current)?.rank, let to = mode(next)?.rank, from != to else { return false }
        return to < from || raisesOpen
    }
}

/// A permission mode of an agent: how much it does without asking. Mirrors `AgentMode` in
/// `proto/src/agent.rs`.
public struct AgentMode: Codable, Sendable, Hashable, Identifiable {
    /// What the mode is, for the app to name it in its own words.
    public enum Kind: String, Codable, Sendable {
        case plan, ask, acceptEdits = "accept_edits", auto, bypass, dontAsk = "dont_ask"
        /// A kind this app doesn't know: the mode is named by the agent's `title`.
        case other

        public init(from decoder: any Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }

    /// What the agent takes: `acceptEdits`.
    public let id: String
    public let kind: Kind
    /// The agent's own name for it.
    public let title: String
    /// The agent's line on what it does.
    public let description: String?
    /// How much it does without asking, from 0; none for a mode outside that order.
    public let rank: Int?
    /// The app offers it to pick; one that isn't, it only names.
    public let offered: Bool

    public init(id: String, kind: Kind, title: String, description: String? = nil, rank: Int? = nil, offered: Bool = true) {
        self.id = id
        self.kind = kind
        self.title = title
        self.description = description
        self.rank = rank
        self.offered = offered
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        rank = try c.decodeIfPresent(Int.self, forKey: .rank)
        offered = try c.decodeIfPresent(Bool.self, forKey: .offered) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, description, rank, offered
    }
}
