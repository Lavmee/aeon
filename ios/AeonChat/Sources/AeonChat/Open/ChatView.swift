#if !AEON_CHAT_SDK
import SwiftUI

/// The open chat: the rows from the bottom up, and the composer under them, over the keyboard. It
/// does what the app needs of ForeskoChatSDK's chat, plainly: it starts at the newest row and
/// follows new ones while at the bottom (keeping the viewport still when scrolled up), keeps its
/// place when an earlier page goes in above (rows have stable ids), and draws the app's own rows
/// with `chatCustomMessage`. What it lacks is the SDK's polish: the composer moving with the
/// keyboard frame by frame, full Markdown, the keyboard brought up ahead of time.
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
    @State private var isAtBottom = true
    @State private var isInteracting = false

    public init(messageCount: Int, message: @escaping (Int) -> ChatMessage, @ViewBuilder composer: () -> Composer) {
        self.messageCount = messageCount
        self.message = message
        self.composer = composer()
    }

    public var body: some View {
        let messages = (0..<messageCount).map(message)
        let followsBottom = isAtBottom && !isInteracting
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(messages) { message in
                        row(message)
                            .id(message.id)
                    }
                }
                .padding(.vertical, 12)
            }
            // From the newest row; a short history sits at the bottom, by the composer, or at the top.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(look.shortHistory == .bottom ? .bottom : .top, for: .alignment)
            .defaultScrollAnchor(followsBottom ? .bottom : .top, for: .sizeChanges)
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.visibleRect.maxY >= geo.contentSize.height - 12
            } action: { _, atBottom in
                isAtBottom = atBottom
            }
            .onScrollPhaseChange { _, phase in
                isInteracting = phase == .interacting
            }
            .onChange(of: HistoryEdges(messages)) { old, new in
                guard new.count > old.count else { return }
                // Earlier page inserted above the current top: keep the previous first content row at the top.
                if old.count > 1, new.last == old.last,
                   new.first != old.first || (old.second != nil && new.second != old.second) {
                    let anchor: String? = if new.first != old.first, let first = old.first, messages.contains(where: { $0.id == first }) {
                        first
                    } else {
                        old.second
                    }
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                } else if new.last != old.last, new.lastIsOutgoing, !isAtBottom, let last = new.last {
                    // User sent a message while scrolled up: return to the bottom to show it.
                    isAtBottom = true
                    withAnimation(.smooth) { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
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

    /// The edges of the message list, used to tell prepended earlier pages from newly sent messages.
    private struct HistoryEdges: Equatable {
        let count: Int
        let first: String?
        let second: String?
        let last: String?
        let lastIsOutgoing: Bool

        init(_ messages: [ChatMessage]) {
            count = messages.count
            first = messages.first?.id
            second = messages.count > 1 ? messages[1].id : nil
            last = messages.last?.id
            lastIsOutgoing = messages.last?.direction == .outgoing
        }
    }
}
#endif
