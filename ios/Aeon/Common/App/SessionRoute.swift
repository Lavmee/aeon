import AeonCore
import Foundation

/// A session to open: which Mac it is on, and which it is.
struct SessionRoute: Hashable, Codable {
    let hostId: String
    let sessionId: String
    let title: String

    // Identity is the Mac and the session alone: the title changes as Claude names it.
    static func == (lhs: SessionRoute, rhs: SessionRoute) -> Bool {
        lhs.hostId == rhs.hostId && lhs.sessionId == rhs.sessionId
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(hostId)
        hasher.combine(sessionId)
    }

    init(hostId: String, sessionId: String, title: String) {
        self.hostId = hostId
        self.sessionId = sessionId
        self.title = title
    }

    init(_ session: SessionInfo, hostId: String) {
        self.init(hostId: hostId, sessionId: session.id, title: session.displayTitle)
    }
}
