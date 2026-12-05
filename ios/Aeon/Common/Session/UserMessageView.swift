import AeonCore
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
                    .accessibilityLabel("Attachment: \(URL(fileURLWithPath: path).lastPathComponent)")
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
                        .accessibilityLabel("Send Again")
                    }
                }
            }
            switch message.state {
            case .sending:
                Text("Sending…")
                    .textStyle(.caption)
                    .foregroundStyle(.inkMuted)
            case .queued:
                Label {
                    Text("Will send when the connection is back")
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
                    Text("Not sent")
                        .foregroundStyle(.dangerInk)
                    Text("·")
                        .foregroundStyle(.inkSecondary)
                        .accessibilityHidden(true)
                    Button("Send Again") {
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
            case .waiting:
                WaitingActions(id: id)
            case .steering:
                // In the turn now, past changing: the chat shows it read once the transcript has it.
                Label {
                    Text("\(model.agentName) reads it after the current step")
                } icon: {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                .labelStyle(.titleAndIcon)
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
                .padding(.top, 2)
            case .withdrawn:
                Text("Canceled")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            case .sent, .delivered:
                EmptyView()
            }
        }
        .frame(maxWidth: 300, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// What you wrote; while it waits for the Mac, the turn or the tool calls running, quieter, and
    /// outlined while it may still change; taken back, struck through.
    private func bubble(_ text: String) -> some View {
        let quiet = [.queued, .waiting, .steering, .withdrawn].contains(message.state)
        return Text(text)
            .textStyle(.bodyLarge)
            .strikethrough(message.state == .withdrawn, color: .inkSecondary)
            .foregroundStyle(quiet ? Color.inkSecondary : Color.ink)
            .tint(.accent)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(message.state == .waiting ? Color.clear : Color.surface, in: .rect(cornerRadius: 20, style: .continuous))
            .overlay {
                if message.state == .waiting {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.inkFaint, style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                }
            }
            .opacity(message.state == .withdrawn ? 0.6 : 1)
    }
}

/// Under a message sent while Claude works: it waits for the turn, and until then it can be
/// changed or taken back, or, in a session on the Mac that takes it, sent into the turn.
private struct WaitingActions: View {
    @Environment(SessionModel.self) private var model
    let id: String

    var body: some View {
        let busy = model.changingMessages.contains(id)
        // One line in any language, as the row's height is measured once: where the words don't
        // fit, the clock alone says when.
        ViewThatFits(in: .horizontal) {
            actions(sayingWhen: true)
            actions(sayingWhen: false)
        }
        .font(.footnote)
        .fontWeight(.medium)
        .buttonStyle(.plain)
        .disabled(busy)
        .opacity(busy ? 0.5 : 1)
        .frame(minHeight: 28)
    }

    private func actions(sayingWhen: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.inkSecondary)
                .accessibilityLabel(Text("After this turn"))
                .accessibilityHidden(sayingWhen)
            if sayingWhen {
                Text("After this turn")
                    .foregroundStyle(.inkSecondary)
            }
            dot
            if model.sendsNow {
                Button("Send Now") { model.sendNow(messageID: id) }
                    .foregroundStyle(.accent)
                dot
            }
            Button("Edit") { model.edit(messageID: id) }
                .foregroundStyle(.accent)
            dot
            Button("Unsend") { model.withdraw(messageID: id) }
                .foregroundStyle(.dangerInk)
        }
        .lineLimit(1)
        .fixedSize()
    }

    private var dot: some View {
        Text("·")
            .foregroundStyle(.inkSecondary)
            .accessibilityHidden(true)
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
        .accessibilityHint("Open full screen")
    }
}
