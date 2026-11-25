import Foundation

/// A quiet line in the chat, such as "context compacted".
struct Notice: Hashable, Sendable {
    let text: String
}
