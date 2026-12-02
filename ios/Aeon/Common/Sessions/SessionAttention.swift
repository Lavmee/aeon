import Foundation

enum SessionAttention: Equatable {
    case none
    case running
    /// Claude waits for the person: an answer on this phone, or at the Mac's own window.
    case waiting
}

/// What a running session is doing, for its row in the list.
struct SessionActivity: Equatable {
    /// When the turn started.
    let since: Date?
    /// The tool Claude is in, when the phone follows the session.
    let tool: String?
}
