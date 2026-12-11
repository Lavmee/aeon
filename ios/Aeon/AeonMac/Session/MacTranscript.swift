import AeonChat
import SwiftUI

/// The session's history in the window: the iPhone's rows, in a column the width a line reads
/// well at, across a scroll view as wide as the window. It starts at the newest row and follows
/// new ones; earlier pages go in above without moving what is on screen, as rows keep their ids.
struct MacTranscript: View {
    let model: SessionModel
    /// A line to show, as a search found it: scrolled to once it is there.
    @Binding var focusLine: UInt64?

    var body: some View {
        // Read here so that any change, in place or appended, draws again. Claude's question once
        // its turn is over comes after its last words; what Claude does now comes last, where its
        // answer will be.
        let messages = model.messages
        let step = model.shownNextStep
        let live = model.liveStatus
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
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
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
