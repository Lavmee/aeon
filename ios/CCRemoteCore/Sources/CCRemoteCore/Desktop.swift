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
    /// A message, submitted as if typed in that session.
    case message(String)
    /// Stops the running turn.
    case interrupt
    /// Answers a permission request that came on the session's subscription. When allowing, the
    /// tool may run with `updatedInput` (the answers to Claude's questions) and the session take
    /// `updatedPermissions` (the mode a plan goes on in).
    case decide(requestId: String, decision: DesktopDecision, message: String?,
                updatedInput: JSONValue? = nil, updatedPermissions: JSONValue? = nil)

    private enum CodingKeys: String, CodingKey {
        case type, text, decision, message
        case requestId = "request_id"
        case updatedInput = "updated_input"
        case updatedPermissions = "updated_permissions"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text):
            try container.encode("message", forKey: .type)
            try container.encode(text, forKey: .text)
        case .interrupt:
            try container.encode("interrupt", forKey: .type)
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

public enum DesktopDecision: String, Encodable, Sendable {
    case allow
    case deny
    /// Leave it to the person at the Mac: the session shows its own dialog.
    case ask
}
