import SwiftUI

/// The top row of a session whose earlier messages are still on the Mac: a tap brings a page of
/// them, from what the phone kept or from the Mac.
struct EarlierMessagesView: View {
    @Environment(SessionModel.self) private var model
    let row: EarlierMessages

    var body: some View {
        Button {
            model.loadEarlier()
        } label: {
            HStack(spacing: 8) {
                if row.state == .loading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: row.state == .failed ? "exclamationmark.arrow.circlepath" : "arrow.up.circle")
                }
                Text(row.state == .failed ? "Не загрузилось · Повторить" : "Показать ранние сообщения")
            }
            .textStyle(.footnote, weight: .medium)
            .foregroundStyle(row.state == .failed ? Color.dangerInk : Color.inkSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.fillMuted, in: .capsule)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(row.state == .loading)
    }
}
