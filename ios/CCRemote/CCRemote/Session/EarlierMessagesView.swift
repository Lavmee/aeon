import SwiftUI

/// The top row of a session whose earlier messages are still on the Mac. Coming on screen as you
/// scroll up, it brings a page of them, from what the phone kept or from the Mac: they go above,
/// and the chat stays where it is. When that fails, a tap tries again.
struct EarlierMessagesView: View {
    @Environment(SessionModel.self) private var model
    let row: EarlierMessages

    var body: some View {
        Group {
            if row.state == .failed {
                Button {
                    model.loadEarlier()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.arrow.circlepath")
                        Text("Не загрузилось · Повторить")
                    }
                    .foregroundStyle(.dangerInk)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.fillMuted, in: .capsule)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Загружаю ранние сообщения")
                        .foregroundStyle(.inkSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .textStyle(.footnote, weight: .medium)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        .onAppear {
            if row.state == .idle { model.loadEarlier() }
        }
    }
}
