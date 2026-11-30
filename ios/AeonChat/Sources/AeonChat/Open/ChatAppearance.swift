#if !AEON_CHAT_SDK
import SwiftUI

/// How the chat looks: its style, and what of ForeskoChatSDK's appearance the app sets.
public enum ChatStyle: Hashable, Sendable {
    /// Answers as text across the page, your messages in bubbles.
    case assistant
    /// Bubbles on both sides.
    case messenger
}

public struct ChatAppearance: Sendable {
    public struct Bubbles: Sendable {
        /// How wide an answer may get.
        public var incomingMaxWidth: CGFloat = 640
        public var showsTime = true

        public init() {}
    }

    /// Where a history shorter than the screen sits.
    public enum ShortHistory: Sendable {
        case top
        case bottom
    }

    public var bubbles = Bubbles()
    public var shortHistory: ShortHistory = .top

    public init() {}

    public static let standard = ChatAppearance()
}

/// The keyboard ForeskoChatSDK can bring up ahead of time; the open chat leaves it to iOS.
public enum ChatKeyboard {
    @MainActor public static func prewarm() {}
}

/// What the chat shows while it has no rows: a title with a line under it, or a view of the app's.
enum ChatEmptyState {
    case text(title: String, message: String?)
    case view(() -> AnyView)
}

/// The app's own rows, drawn from their values.
struct ChatCustomRenderer {
    let render: (ChatMessage) -> AnyView
}

/// What "Retry" under a message that didn't go does. In a struct, as the environment compares
/// its values and a bare closure never compares equal.
struct ChatRetry {
    let action: (ChatMessage) -> Void
}

extension EnvironmentValues {
    @Entry var chatStyle: ChatStyle = .assistant
    @Entry var chatAccent: Color = .accentColor
    @Entry var chatLook: ChatAppearance = .standard
    @Entry var chatCustom: ChatCustomRenderer? = nil
    @Entry var chatEmpty: ChatEmptyState? = nil
    @Entry var chatRetry: ChatRetry? = nil
}

public extension View {
    func chatStyle(_ style: ChatStyle) -> some View {
        environment(\.chatStyle, style)
    }

    func chatAccentColor(_ color: Color) -> some View {
        environment(\.chatAccent, color)
    }

    func chatAppearance(_ appearance: ChatAppearance) -> some View {
        environment(\.chatLook, appearance)
    }

    /// Draws the rows with a value of the app's own (`ChatMessage.custom`).
    func chatCustomMessage<Content: View>(@ViewBuilder _ content: @escaping (ChatMessage) -> Content) -> some View {
        environment(\.chatCustom, ChatCustomRenderer { AnyView(content($0)) })
    }

    func chatEmptyState(title: String, message: String? = nil) -> some View {
        environment(\.chatEmpty, .text(title: title, message: message))
    }

    func chatEmptyState<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        environment(\.chatEmpty, .view { AnyView(content()) })
    }

    /// Called when someone taps "Retry" under a message that didn't go.
    func onRetrySending(_ action: @escaping (ChatMessage) -> Void) -> some View {
        environment(\.chatRetry, ChatRetry(action: action))
    }
}

extension ShapeStyle where Self == Color {
    /// Under Claude's bubbles and code: the system's grouped fill, as each platform names it.
    static var chatBubbleFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}
#endif
