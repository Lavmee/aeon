import Foundation

/// What a decision is, and the replies its agent takes: a client offers only those. Mirrors `Ask`
/// in `proto/src/decision.rs`.
public struct Ask: Decodable, Sendable, Hashable {
    public enum Kind: String, Decodable, Sendable, Hashable {
        /// May the call run.
        case permission
        /// The agent's questions to the person.
        case questions
        /// May the agent go ahead with its plan.
        case plan
        /// A kind this app doesn't know: it can only be answered at the agent's own window.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let kind: Kind
    /// Besides `Reply.pass`, which depends on where the decision waits.
    public let offers: [Offer]

    /// What a Mac from before the neutral decisions sends: nothing this app can answer with.
    public static let unknown = Ask(kind: .unknown, offers: [])

    public init(kind: Kind, offers: [Offer]) {
        self.kind = kind
        self.offers = offers
    }

    public var allows: Bool { offers.contains(.allow) }

    /// The agent reads a message with a refusal: the person may say why.
    public var deniesWithNote: Bool { offers.contains(.deny(note: true)) }

    public var denies: Bool { offers.contains { if case .deny = $0 { true } else { false } } }

    /// The calls of `scope` may be allowed from now on.
    public func allowsAlways(_ scope: String) -> Bool { offers.contains(.allowAlways(scope: scope)) }

    /// The permission modes a plan may go on in, in the agent's own names; `nil` when it can't be
    /// approved from here.
    public var approvalModes: [String]? {
        offers.lazy.compactMap { if case .approve(let modes) = $0 { modes } else { nil } }.first
    }
}

/// A reply an agent takes to a decision.
public enum Offer: Decodable, Sendable, Hashable {
    case allow
    /// The call, and those of `scope` from now on: `edits`, the session's file edits.
    case allowAlways(scope: String)
    /// With `note`, the agent reads a message with it.
    case deny(note: Bool)
    case answers
    /// In one of `modes`; in the session's own when there are none.
    case approve(modes: [String])
    case revise
    /// One this app doesn't know.
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type, scope, note, modes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "allow": self = .allow
        case "allow_always": self = .allowAlways(scope: try c.decode(String.self, forKey: .scope))
        case "deny": self = .deny(note: try c.decodeIfPresent(Bool.self, forKey: .note) ?? false)
        case "answers": self = .answers
        case "approve": self = .approve(modes: try c.decodeIfPresent([String].self, forKey: .modes) ?? [])
        case "revise": self = .revise
        default: self = .unknown
        }
    }
}

/// A person's reply to a decision (`Request.reply`). Mirrors `Reply` in `proto/src/decision.rs`.
public enum Reply: Encodable, Sendable, Hashable {
    case allow
    case allowAlways(scope: String)
    /// `message`: what the agent reads of it.
    case deny(message: String?)
    case answers([QuestionReply])
    case approve(mode: String?)
    /// `message`: what to change, as the agent reads it.
    case revise(message: String?)
    /// Leaves it to the person at the agent's own window on the computer.
    case pass

    private enum CodingKeys: String, CodingKey {
        case type, scope, message, answers, mode
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .allow:
            try c.encode("allow", forKey: .type)
        case .allowAlways(let scope):
            try c.encode("allow_always", forKey: .type)
            try c.encode(scope, forKey: .scope)
        case .deny(let message):
            try c.encode("deny", forKey: .type)
            try c.encodeIfPresent(message, forKey: .message)
        case .answers(let answers):
            try c.encode("answers", forKey: .type)
            try c.encode(answers, forKey: .answers)
        case .approve(let mode):
            try c.encode("approve", forKey: .type)
            try c.encodeIfPresent(mode, forKey: .mode)
        case .revise(let message):
            try c.encode("revise", forKey: .type)
            try c.encodeIfPresent(message, forKey: .message)
        case .pass:
            try c.encode("pass", forKey: .type)
        }
    }

    /// The call goes ahead.
    public var allows: Bool {
        switch self {
        case .allow, .allowAlways, .answers, .approve: true
        case .deny, .revise, .pass: false
        }
    }
}

/// The person's answer to one of the agent's questions.
public struct QuestionReply: Encodable, Sendable, Hashable {
    public let question: String
    /// The labels of the options picked, in their order.
    public let picked: [String]
    /// What the person wrote in place of, or besides, the options.
    public let text: String?

    public init(question: String, picked: [String], text: String?) {
        self.question = question
        self.picked = picked
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case question, picked, text
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(question, forKey: .question)
        if !picked.isEmpty { try c.encode(picked, forKey: .picked) }
        try c.encodeIfPresent(text, forKey: .text)
    }
}
