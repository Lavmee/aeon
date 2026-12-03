#if !AEON_CHAT_SDK
import SwiftUI

/// The open chat: the rows from the bottom up, and the composer under them, over the keyboard. It
/// does what the app needs of ForeskoChatSDK's chat, plainly: it starts at the newest row and follows
/// new ones, keeps its place when an earlier page goes in above (rows have stable ids), and draws the
/// app's own rows with `chatCustomMessage`. What it lacks is the SDK's polish: the composer moving
/// with the keyboard frame by frame, full Markdown, the keyboard brought up ahead of time.
public struct ChatView<Composer: View>: View {
    private let messageCount: Int
    private let message: (Int) -> ChatMessage
    private let composer: Composer

    @Environment(\.chatStyle) private var style
    @Environment(\.chatAccent) private var accent
    @Environment(\.chatLook) private var look
    @Environment(\.chatCustom) private var custom
    @Environment(\.chatEmpty) private var empty
    @Environment(\.chatRetry) private var retry
    @State private var position = ScrollPosition(edge: .bottom)

    public init(messageCount: Int, message: @escaping (Int) -> ChatMessage, @ViewBuilder composer: () -> Composer) {
        self.messageCount = messageCount
        self.message = message
        self.composer = composer()
    }

    public var body: some View {
        let messages = (0..<messageCount).map(message)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(messages) { message in
                    row(message)
                        .id(message.id)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 12)
        }
        // From the newest row; a short history sits at the bottom, by the composer, or at the top.
        .defaultScrollAnchor(look.shortHistory == .bottom ? .bottom : .top)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollPosition($position)
        .scrollDismissesKeyboard(.interactively)
        // Over the history, above the composer: with the keyboard up it stays clear of the field.
        .overlay {
            if messages.isEmpty, let empty {
                switch empty {
                case .text(let title, let message):
                    VStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                        if let message {
                            Text(message)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(32)
                case .view(let content):
                    content()
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composer
        }
    }

    @ViewBuilder
    private func row(_ message: ChatMessage) -> some View {
        let outgoing = message.direction == .outgoing
        Group {
            if message.custom != nil {
                custom?.render(message)
            } else if outgoing || style == .messenger {
                bubble(message, outgoing: outgoing)
            } else {
                MarkdownText(text: message.text)
                    .frame(maxWidth: look.bubbles.incomingMaxWidth, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
        .padding(.horizontal, 16)
    }

    /// Your message: a bubble on the right, with how its sending goes under it.
    private func bubble(_ message: ChatMessage, outgoing: Bool) -> some View {
        VStack(alignment: outgoing ? .trailing : .leading, spacing: 4) {
            Text(message.text)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(outgoing ? accent.opacity(0.16) : .chatBubbleFill, in: .rect(cornerRadius: 18, style: .continuous))
            switch message.status {
            case .sending:
                ProgressView()
                    .controlSize(.mini)
            case .failed:
                Button(String(localized: "Not sent · Retry", bundle: .module)) { retry?.action(message) }
                    .font(.caption)
                    .foregroundStyle(.red)
            case .sent:
                EmptyView()
            }
        }
        .frame(maxWidth: 560, alignment: outgoing ? .trailing : .leading)
    }
}
#endif
