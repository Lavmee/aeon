import SwiftUI

/// The files of the next message, over the field: photos as themselves, documents by name; each
/// with a cross, and a ring while it goes to the Mac.
struct AttachmentStrip: View {
    let attachments: ComposerAttachments

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments.items) { item in
                    tile(item)
                }
            }
            .padding(.horizontal, 2)
            .padding(.top, 8)
        }
        .scrollIndicators(.hidden)
    }

    private func tile(_ item: ComposerAttachment) -> some View {
        ZStack {
            if let preview = item.preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "doc")
                        .font(.system(size: 20))
                    Text(item.name)
                        .textStyle(.caption)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 4)
                }
                .foregroundStyle(.inkSecondary)
            }
            switch item.state {
            case .uploading:
                Color.black.opacity(0.35)
                ProgressView()
                    .tint(.white)
            case .failed:
                Color.black.opacity(0.45)
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.white)
            case .uploaded:
                EmptyView()
            }
        }
        .frame(width: 64, height: 64)
        .background(.fillMuted)
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button("Remove \(item.name)", systemImage: "xmark.circle.fill") {
                attachments.remove(item.id)
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 18))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.6))
            .buttonStyle(.plain)
            .padding(3)
            .contentShape(.rect.inset(by: -8))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility(item))
    }

    private func accessibility(_ item: ComposerAttachment) -> String {
        switch item.state {
        case .uploading: String(localized: "\(item.name), uploading")
        case .uploaded: item.name
        case .failed(let reason): String(localized: "\(item.name), not sent: \(reason)")
        }
    }
}
