import Foundation

/// A message a search found on the Mac. Mirrors `MessageHit` in `proto/src/lib.rs`.
public struct MessageHit: Decodable, Sendable, Hashable, Identifiable {
    public let sessionId: String
    /// The transcript line it is in: subscribing from a little before it shows it in place.
    public let line: UInt64
    /// `user` or `assistant`.
    public let role: String
    /// The words around the match, on one line, with `…` where cut.
    public let snippet: String
    /// Where the query is in `snippet`, in UTF-16 code units, as `NSRange` counts.
    public let ranges: [NSRange]
    public let timestamp: String?

    public var id: String { "\(sessionId)/\(line)" }
    public var isClaude: Bool { role == "assistant" }

    private enum CodingKeys: String, CodingKey {
        case line, role, snippet, ranges, timestamp
        case sessionId = "session_id"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        line = try c.decode(UInt64.self, forKey: .line)
        role = try c.decode(String.self, forKey: .role)
        snippet = try c.decode(String.self, forKey: .snippet)
        ranges = try c.decodeIfPresent([[Int]].self, forKey: .ranges)?.compactMap { pair in
            guard pair.count == 2, pair[1] >= pair[0] else { return nil }
            return NSRange(location: pair[0], length: pair[1] - pair[0])
        } ?? []
        timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp)
    }

    /// Where the query is in `snippet`, as ranges of its characters.
    public var highlighted: [Range<String.Index>] {
        ranges.compactMap { Range($0, in: snippet) }
    }
}

/// What a search on the Mac says, as it goes.
public enum SearchEvent: Sendable {
    /// One session that matches, by its name or by these of its messages.
    case hits(SessionInfo, [MessageHit])
    /// The search ended: `more` when sessions are left, before `beforeMs`.
    case end(more: Bool, beforeMs: UInt64?)
}
