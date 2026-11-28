#if !AEON_CHAT_SDK
import Foundation

/// One row of the chat: a text, or a value of the app's own that it draws itself
/// (`chatCustomMessage`). The same names as ForeskoChatSDK's, for the part of it the app uses.
public struct ChatMessage: Identifiable, Hashable, Sendable {
    public enum Direction: Hashable, Sendable {
        case incoming
        case outgoing
    }

    public enum Status: Hashable, Sendable {
        case sent
        case sending(progress: Double)
        case failed
    }

    /// Stable across updates: a row keeps its place, and an earlier page goes in above it.
    public let id: String
    public var direction: Direction
    public var text: String
    /// When it was said, where that is known: a transcript line may not say.
    public var date: Date?
    public var status: Status
    public var custom: ChatCustomContent?

    public init(id: String = UUID().uuidString, _ direction: Direction, _ text: String, date: Date? = nil, status: Status = .sent) {
        self.id = id
        self.direction = direction
        self.text = text
        self.date = date
        self.status = status
    }

    /// A row the app draws itself, with this value.
    public static func custom(id: String = UUID().uuidString, _ direction: Direction, _ value: some Hashable, date: Date? = nil) -> ChatMessage {
        var message = ChatMessage(id: id, direction, "", date: date)
        message.custom = ChatCustomContent(value)
        return message
    }
}

/// A value of the app's own in a row. Equal values draw the same, so the chat redraws a row only
/// when its value changes.
public struct ChatCustomContent: Hashable, @unchecked Sendable {
    // Only ever read on the main actor, where the chat draws.
    private let value: AnyHashable

    public init(_ value: some Hashable) {
        self.value = AnyHashable(value)
    }

    public func value<T>(as type: T.Type) -> T? {
        value.base as? T
    }
}
#endif
