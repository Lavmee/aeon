import SwiftUI

/// Your message: a quiet gray bubble at the trailing edge, with the files it named over it. Blue
/// is for what acts; your words are not a button.
struct UserMessageView: View {
    @Environment(SessionModel.self) private var model
    let id: String
    let message: UserMessage

    var body: some View {
        let (text, files) = AttachedFiles.split(message.text)
        VStack(alignment: .trailing, spacing: message.state == .failed ? 2 : 4) {
            // The files the message names, by name: they are on the Mac, not here.
            ForEach(files, id: \.self) { path in
                Label(URL(fileURLWithPath: path).lastPathComponent, systemImage: AttachedFiles.isImage(path) ? "photo" : "doc")
                    .textStyle(.footnote, weight: .medium)
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.fillMuted, in: .capsule)
                    .accessibilityLabel("Вложение: \(URL(fileURLWithPath: path).lastPathComponent)")
            }
            if !text.isEmpty {
                HStack(spacing: 4) {
                    bubble(text)
                    if message.state == .failed {
                        // On the bubble's side, as Messages marks one that didn't go.
                        Button {
                            model.retry(messageID: id)
                        } label: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 22))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.danger)
                                .frame(width: 32, height: 32)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, -5)
                        .accessibilityLabel("Отправить снова")
                    }
                }
            }
            switch message.state {
            case .sending:
                Text("Отправляется…")
                    .textStyle(.caption)
                    .foregroundStyle(.inkMuted)
            case .queued:
                Label {
                    Text("Отправится, когда Mac вернётся")
                } icon: {
                    Image(systemName: "clock")
                        .font(.system(size: 12, weight: .semibold))
                }
                .labelStyle(.titleAndIcon)
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
                .padding(.top, 2)
            case .failed:
                HStack(spacing: 4) {
                    Text("Не отправлено")
                        .foregroundStyle(.dangerInk)
                    Text("·")
                        .foregroundStyle(.inkSecondary)
                        .accessibilityHidden(true)
                    Button("Отправить снова") {
                        model.retry(messageID: id)
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(.accent)
                    .buttonStyle(.plain)
                    .frame(minHeight: 28)
                    .contentShape(.rect)
                }
                .font(.footnote)
                .padding(.trailing, 31)
            case .sent, .delivered:
                EmptyView()
            }
        }
        .frame(maxWidth: 300, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// What you wrote; while it waits for the Mac, quieter.
    private func bubble(_ text: String) -> some View {
        Text(text)
            .textStyle(.bodyLarge)
            .foregroundStyle(message.state == .queued ? Color.inkSecondary : Color.ink)
            .tint(.accent)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }
}
