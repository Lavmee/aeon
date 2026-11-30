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

    /// `{"recap": …, "ask": …, "actions": [{"label": …}, {"action": "commit"}]}`; none without a
    /// question: a recap alone draws no box.
    init?(id: String, input: JSONValue) {
        guard let question = input["ask"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty
        else { return nil }
        self.id = id
        self.question = question
        recap = input["recap"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        replies = (input["actions"]?.array ?? []).compactMap { action in
            guard action["action"]?.string == nil,
                  let label = action["label"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty
            else { return nil }
            return label
        }
    }
}

/// Over the field when Claude's turn ended with a question: what it did, the question, and its
/// answers as buttons, as the desktop app's box has them. A button sends its words, as typed; the
/// field answers otherwise.
struct NextStepCard: View {
    let step: NextStep
    /// Off while a message can't go.
    let canAnswer: Bool
    let onReply: (String) -> Void
    let onClose: () -> Void
    /// The recap opened whole: it is cut to four lines, and a tap shows the rest.
    @State private var isRecapOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 6) {
                    if !step.recap.isEmpty {
                        Text(step.recap)
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                            .lineLimit(isRecapOpen ? nil : 4)
                            .onTapGesture { isRecapOpen.toggle() }
                    }
                    Text(step.question)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.ink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityAction(named: isRecapOpen ? Text("Collapse") : Text("Show in Full")) { isRecapOpen.toggle() }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.inkSecondary)
                        .frame(width: 36, height: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.top, -8)
                .padding(.trailing, -8)
                .accessibilityLabel("Hide")
            }
            if !step.replies.isEmpty {
                // Side by side while they fit, one under another when they don't.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons }
                    VStack(alignment: .leading, spacing: 8) { buttons }
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 14)
        .background(.surface, in: .rect(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, ComposerMetrics.inset)
    }

    private var buttons: some View {
        ForEach(Array(step.replies.enumerated()), id: \.offset) { index, reply in
            let isPick = index == 0
            Button { onReply(reply) } label: {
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
