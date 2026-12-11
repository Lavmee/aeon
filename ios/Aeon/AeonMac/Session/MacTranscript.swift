import AeonChat
import SwiftUI

/// The session's history in the window: the iPhone's rows, in a column the width a line reads
/// well at, across a scroll view as wide as the window. It starts at the newest row and follows
/// new ones while at the bottom (keeping the viewport still when scrolled up); earlier pages go in
/// above without moving what is on screen, as rows keep their ids.
struct MacTranscript: View {
    let model: SessionModel
    /// A line to show, as a search found it: scrolled to once it is there.
    @Binding var focusLine: UInt64?
    @State private var isAtBottom = true
    @State private var isInteracting = false

    var body: some View {
        // Read here so that any change, in place or appended, draws again. Claude's question once
        // its turn is over comes after its last words; what Claude does now comes last, where its
        // answer will be.
        let messages = model.messages
        let step = model.shownNextStep
        let live = model.liveStatus
        let followsBottom = isAtBottom && !isInteracting
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(messages) { message in
                        row(message)
                            .id(message.id)
                    }
                    if let step {
                        NextStepRow(step: step)
                            .id("next-step.\(step.id)")
                    }
                    if let live {
                        LiveStatusView(status: live)
                            .id(LiveStatus.id)
                    }
                }
                .frame(maxWidth: MacMetrics.column)
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(followsBottom ? .bottom : .top, for: .sizeChanges)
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
                if old.count > 1, new.last == old.last,
                   new.first != old.first || (old.second != nil && new.second != old.second) {
                    let anchor: String? = if new.first != old.first, let first = old.first, messages.contains(where: { $0.id == first }) {
                        first
                    } else {
                        old.second
                    }
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                } else if new.last != old.last, new.lastIsOutgoing, !isAtBottom, let last = new.last {
                    isAtBottom = true
                    withAnimation(.smooth) { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
            .onChange(of: FocusTarget(line: focusLine, count: messages.count), initial: true) { _, target in
                guard let line = target.line, let message = messages.first(where: { $0.id.hasPrefix("\(line).") }) else { return }
                withAnimation(.smooth) { proxy.scrollTo(message.id, anchor: .center) }
                focusLine = nil
            }
        }
        .overlay {
            if messages.isEmpty, live == nil {
                VStack(spacing: 6) {
                    if model.isLoaded {
                        Text("Nothing here yet")
                            .font(.headline)
                        Text("Tell \(model.agentName) what to do in this session.")
                            .foregroundStyle(.inkSecondary)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading…")
                            .foregroundStyle(.inkSecondary)
                    }
                }
            }
        }
        .onChange(of: ThoughtTranslation.shared.revision) {
            model.syncThoughtTranslations()
        }
    }

    /// What a scroll to a found line waits on: the line, and the rows as they come.
    private struct FocusTarget: Equatable {
        let line: UInt64?
        let count: Int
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

    @ViewBuilder
    private func row(_ message: ChatMessage) -> some View {
        if let user = message.custom?.value(as: UserMessage.self) {
            UserMessageView(id: message.id, message: user)
        } else if let group = message.custom?.value(as: StepGroup.self) {
            StepGroupView(id: message.id, group: group)
        } else if let summary = message.custom?.value(as: TurnSummary.self) {
            TurnSummaryView(summary: summary)
        } else if let notice = message.custom?.value(as: Notice.self) {
            NoticeView(notice: notice)
        } else if let earlier = message.custom?.value(as: EarlierMessages.self) {
            EarlierMessagesView(row: earlier)
        } else if let status = message.custom?.value(as: LiveStatus.self) {
            LiveStatusView(status: status)
        } else if let thought = message.custom?.value(as: ThoughtText.self) {
            ThoughtTextView(id: message.id, thought: thought)
        } else if message.direction == .incoming {
            MarkdownBlocks(markdown: message.text)
        } else {
            Text(message.text)
                .textSelection(.enabled)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(.surface, in: .rect(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
