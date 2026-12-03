import Foundation

/// A decision Claude waits on in some session, from a session list that follows them
/// (`RemoteHost.watchSessions(decisions:)`). Mirrors `Decision` in `proto/src/lib.rs`.
public struct WaitingDecision: Decodable, Sendable, Hashable, Identifiable {
    public let sessionId: String
    /// What Claude asks, as a session's own stream would tell it.
    public let request: PermissionRequest
    /// The session's name, as the Mac's list shows it.
    public let title: String?
    /// The session's agent; none is the Mac's first, Claude Code.
    public let agent: String?
    public let heldBy: Holder
    public let askedAt: Date

    public var id: DecisionKey { DecisionKey(sessionId: sessionId, requestId: request.requestId) }

    private enum CodingKeys: String, CodingKey {
        case title, agent
        case sessionId = "session_id"
        case heldBy = "held_by"
        case askedAtMs = "asked_at_ms"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        request = try PermissionRequest(from: decoder)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        heldBy = try c.decode(Holder.self, forKey: .heldBy)
        askedAt = Date(timeIntervalSince1970: TimeInterval(try c.decode(UInt64.self, forKey: .askedAtMs)) / 1000)
    }
}

/// Who answers a waiting decision: the session open on the Mac, or the Mac's own run.
public enum Holder: Decodable, Sendable, Hashable {
    case desktop
    case run
    /// A holder this version of the app doesn't know: it can only open the session.
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "desktop": self = .desktop
        case "run": self = .run
        case let other: self = .unknown(other)
        }
    }
}

/// A decision by its place: request ids are only unique within their session.
public struct DecisionKey: Decodable, Sendable, Hashable {
    public let sessionId: String
    public let requestId: String

    public init(sessionId: String, requestId: String) {
        self.sessionId = sessionId
        self.requestId = requestId
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case requestId = "request_id"
    }
}
