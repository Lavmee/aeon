import Foundation

enum SessionAttention: Equatable {
    case none
    case running
    /// Claude waits for a permission answer from this phone.
    case waiting
}

/// What a running session is doing, for its row in the list.
struct SessionActivity: Equatable {
    /// When the turn started.
    let since: Date?
    /// The tool Claude is in, when the phone follows the session.
    let tool: String?
}
