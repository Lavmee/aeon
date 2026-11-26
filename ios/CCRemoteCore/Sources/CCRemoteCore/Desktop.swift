import Foundation

/// A session open in Claude Code on the Mac (the desktop app, a terminal) with
/// the cc-remote mod loaded. The phone works in such a session through the mod
/// instead of starting a second Claude in it.
public struct DesktopPresence: Codable, Sendable, Hashable {
    /// Where it is drawn: `desktop`, `terminal`, …
    public let surface: String?
    /// A turn is running.
    public let busy: Bool

    public init(surface: String?, busy: Bool) {
        self.surface = surface
        self.busy = busy
    }
}

/// What a phone can do to a session open on the Mac. Mirrors `DesktopAction` in `proto/src/lib.rs`.
public enum DesktopAction: Encodable, Sendable {
    /// A message, submitted as if typed in that session. While Claude works there it waits on the
    /// Mac until the turn ends, and `id` (the phone's) takes it back or changes it meanwhile.
    case message(String, id: String? = nil)
    /// Stops the running turn.
    case interrupt
    /// Compacts the conversation, as `/compact` there does: only between turns. How it went comes
    /// on the session's subscription.
    case compact
    /// Answers a permission request that came on the session's subscription. When allowing, the
    /// tool may run with `updatedInput` (the answers to Claude's questions) and the session take
    /// `updatedPermissions` (the mode a plan goes on in).
    case decide(requestId: String, decision: DesktopDecision, message: String?,
                updatedInput: JSONValue? = nil, updatedPermissions: JSONValue? = nil)

    private enum CodingKeys: String, CodingKey {
        case type, text, decision, message, id
        case requestId = "request_id"
        case updatedInput = "updated_input"
        case updatedPermissions = "updated_permissions"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text, let id):
            try container.encode("message", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(id, forKey: .id)
        case .interrupt:
            try container.encode("interrupt", forKey: .type)
        case .compact:
            try container.encode("compact", forKey: .type)
        case .decide(let requestId, let decision, let message, let updatedInput, let updatedPermissions):
            try container.encode("decide", forKey: .type)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(decision, forKey: .decision)
            try container.encodeIfPresent(message, forKey: .message)
            try container.encodeIfPresent(updatedInput, forKey: .updatedInput)
            try container.encodeIfPresent(updatedPermissions, forKey: .updatedPermissions)
        }
    }
}

/// How full a session's context window is, as Claude Code on the Mac measured it.
public struct ContextUsage: Sendable, Hashable {
    /// What Claude's last answer was given; none until the first answer after the session started
    /// or was compacted.
    public let tokens: Int?
    /// The model's context window.
    public let window: Int
    /// What fills it, as `/context` estimates it.
    public let parts: ContextParts?

    public init(tokens: Int?, window: Int, parts: ContextParts?) {
        self.tokens = tokens
        self.window = window
        self.parts = parts
    }
}

/// What each of Claude's requests carries besides the conversation, in tokens, as the transcript
/// records it: any session has it, open on the Mac or not.
public struct ContextBase: Sendable, Hashable {
    /// The system prompt.
    public let system: Int
    /// The tool definitions given up front; those loaded on demand count as conversation.
    public let tools: Int

    public init(system: Int, tools: Int) {
        self.system = system
        self.tools = tools
    }
}

/// What fills a context window, in tokens, as `/context` estimates it.
public struct ContextParts: Codable, Sendable, Hashable {
    /// The system prompt and memory files (CLAUDE.md).
    public let system: Int
    /// Tool definitions: Claude Code's own, MCP servers', agents and skills listed.
    public let tools: Int
    /// The conversation.
    public let messages: Int

    public init(system: Int, tools: Int, messages: Int) {
        self.system = system
        self.tools = tools
        self.messages = messages
    }
}

public enum DesktopDecision: String, Encodable, Sendable {
    case allow
    case deny
    /// Leave it to the person at the Mac: the session shows its own dialog.
    case ask
}
