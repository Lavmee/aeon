import SwiftUI

/// What the chat side shows: a session, or a new one about to start, as a new chat in NewChat.
enum OpenChat: Hashable {
    /// A new session, in the folder it was started from, if any.
    case new(folder: String?)
    case session(SessionRoute)

    /// The chat side starts over when this changes: another session, or a new one in another folder.
    var id: String {
        switch self {
        case .new(let folder): "new:\(folder ?? "")"
        case .session(let route): route.sessionId
        }
    }

    var sessionId: String? {
        route?.sessionId
    }

    var route: SessionRoute? {
        if case .session(let route) = self { route } else { nil }
    }
}

/// The chat side: the open session, or a new one; a new one, once started, gives way to its session.
struct OpenChatView: View {
    @Binding var chat: OpenChat

    var body: some View {
        switch chat {
        case .new(let folder):
            NewSessionScreen(initialFolder: folder) { chat = .session($0) }
        case .session(let route):
            SessionView(route: route)
        }
    }
}
