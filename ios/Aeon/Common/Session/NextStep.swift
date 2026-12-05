import AeonCore
import SwiftUI

/// What Claude asked at the end of its turn in the desktop app's next-step box (`wrap_up`): what
/// it did, the decision left to you, and the answers it offers. The box waits until something is
/// said in the session.
struct NextStep: Hashable, Sendable {
    /// The call's id: an answered or closed box stays so.
    let id: String
    let recap: String
    let question: String
    /// What a button sends as your answer, Claude's pick first. The app's own actions (commit,
    /// a pull request) are buttons only on the Mac.
    let replies: [String]

    /// None without a question: a recap alone draws no box.
    init?(id: String, recap: String, question: String?, replies: [String]) {
        guard let question, !question.isEmpty else { return nil }
        self.id = id
        self.recap = recap
        self.question = question
        self.replies = replies
    }
}

/// The chat's last row when Claude's turn ended with a question: what it did, the question, and
/// its answers as buttons, as the desktop app's box has them. A button sends its words, as typed;
/// the field answers otherwise. It scrolls with the chat, whole, and goes once something is said.
struct NextStepRow: View {
    @Environment(SessionModel.self) private var model
    let step: NextStep

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if !step.recap.isEmpty {
                    Text(step.recap)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                }
                Text(step.question)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.ink)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if !step.replies.isEmpty {
                // Side by side while they fit, one under another when they don't.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons }
                    VStack(alignment: .leading, spacing: 8) { buttons }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.surface, in: .rect(cornerRadius: 22, style: .continuous))
    }

    private var buttons: some View {
        // Off while a message can't go.
        let canAnswer = model.canSend
        return ForEach(Array(step.replies.enumerated()), id: \.offset) { index, reply in
            let isPick = index == 0
            Button { model.send(reply) } label: {
                Text(reply)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPick ? Color.white : Color.ink)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .background(isPick ? Color.accentFill : Color.surfaceRaised, in: .capsule)
                    .padding(.vertical, 3)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!canAnswer)
            .opacity(canAnswer ? 1 : 0.5)
            .accessibilityHint("Send the answer")
        }
    }
}
