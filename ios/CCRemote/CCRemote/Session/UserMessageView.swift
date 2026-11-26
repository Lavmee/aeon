import CCRemoteCore
import SwiftUI

/// Your message: a quiet gray bubble at the trailing edge, with its pictures and the files it named
/// over it. Blue is for what acts; your words are not a button.
struct UserMessageView: View {
    @Environment(SessionModel.self) private var model
    let id: String
    let message: UserMessage

    var body: some View {
        let (text, files) = AttachedFiles.split(message.text)
        // Photos sent from a phone, then pictures pasted at the Mac; both come from the Mac.
        let pictures = files.filter(AttachedFiles.isImage).map(model.uploadItem) + message.pictures.map(model.pictureItem)
        VStack(alignment: .trailing, spacing: message.state == .failed ? 2 : 4) {
            if !pictures.isEmpty {
                PictureGrid(pictures: pictures, host: model.pictureHost) { model.shownPicture = $0 }
                    .padding(.bottom, 2)
            }
            // Other files, by name: they are on the Mac, not here.
            ForEach(files.filter { !AttachedFiles.isImage($0) }, id: \.self) { path in
                Label(URL(fileURLWithPath: path).lastPathComponent, systemImage: "doc")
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
                    Text("Отправится, когда связь вернётся")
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

/// A message's pictures at the trailing edge: one at its proportions, several as a grid of
/// squares three across. Their size never waits for the bytes (the Mac tells a picture's size with
/// its line), so the message's height is known before they load.
private struct PictureGrid: View {
    let pictures: [PictureItem]
    let host: RemoteHost
    let onOpen: (PictureKey) -> Void

    /// One picture fits in this box; one of unknown proportions fills it as a square.
    private static let box = CGSize(width: 240, height: 280)

    var body: some View {
        if pictures.count == 1, let picture = pictures.first {
            tile(picture, size: Self.size(of: picture.aspect))
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(Array(stride(from: 0, to: pictures.count, by: 3)), id: \.self) { start in
                    HStack(spacing: 4) {
                        ForEach(pictures[start..<min(start + 3, pictures.count)]) { tile($0, size: CGSize(width: 96, height: 96)) }
                    }
                }
            }
        }
    }

    /// The largest size at the proportions that fits the box, and not thinner than a finger.
    private static func size(of aspect: CGFloat?) -> CGSize {
        guard let aspect else { return CGSize(width: 200, height: 200) }
        let size = aspect >= box.width / box.height
            ? CGSize(width: box.width, height: box.width / aspect)
            : CGSize(width: box.height * aspect, height: box.height)
        return CGSize(width: max(size.width, 72), height: max(size.height, 72))
    }

    private func tile(_ picture: PictureItem, size: CGSize) -> some View {
        Button { onOpen(picture.key) } label: {
            PictureView(key: picture.key, host: host)
                .frame(width: size.width, height: size.height)
                .clipShape(.rect(cornerRadius: 16, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Открыть на весь экран")
    }
}
