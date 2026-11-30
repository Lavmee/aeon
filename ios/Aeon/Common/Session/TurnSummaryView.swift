import SwiftUI

/// The end of a turn: the files it changed, to their diff, and a quiet line with how it ended,
/// how long it took and what it cost.
struct TurnSummaryView: View {
    @Environment(SessionModel.self) private var model
    let summary: TurnSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let changes = summary.changes {
                changesCard(changes)
            }
            HStack(spacing: 6) {
                Image(systemName: mark)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(markColor)
                    .accessibilityHidden(true)
                Text(summary.text)
            }
            .font(.footnote)
            .foregroundStyle(summary.outcome.isFailure ? Color.dangerInk : Color.inkSecondary)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var mark: String {
        switch summary.outcome {
        case .done: "checkmark.circle"
        case .stopped: "stop.circle"
        case .stepLimit, .failed: "xmark.circle"
        }
    }

    private var markColor: Color {
        switch summary.outcome {
        case .done: .success
        case .stopped: .inkSecondary
        case .stepLimit, .failed: .danger
        }
    }

    private func changesCard(_ changes: TurnChanges) -> some View {
        let count = changes.files.count
        return Button {
            model.showsChanges = true
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("\(count) files changed")
                        .foregroundStyle(.ink)
                    Spacer(minLength: 8)
                    DiffLabel.text(changes.diff)
                }
                .font(.subheadline.weight(.semibold))
                Text(changes.files.joined(separator: ", "))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                Divider()
                    .padding(.top, 6)
                HStack {
                    Text("View Changes")
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.accent)
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .contentShape(.rect)
            .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
