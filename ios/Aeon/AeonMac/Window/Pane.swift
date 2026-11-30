import Foundation

/// What the window's main part shows: a session, or a new one about to start.
enum Pane: Hashable, Codable {
    case session(SessionRoute)
    /// A new session, in a folder chosen beforehand, if any.
    case new(folder: String?)

    var route: SessionRoute? {
        if case .session(let route) = self { route } else { nil }
    }
}
