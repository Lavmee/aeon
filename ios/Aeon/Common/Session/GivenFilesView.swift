import AeonCore
import SwiftUI

/// Files Claude gave you to look at, at the leading edge, where its words are: what it says of
/// them, the pictures, each opened over the whole screen on a tap, and the other files by name.
/// Those stay on the Mac.
struct GivenFilesView: View {
    @Environment(SessionModel.self) private var model
    let files: GivenFiles

    var body: some View {
        let pictures = files.pictures.map(model.pictureItem)
        VStack(alignment: .leading, spacing: 8) {
            if let caption = files.caption {
                Text(verbatim: caption)
                    .font(.subheadline)
                    .foregroundStyle(.inkSecondary)
                    .multilineTextAlignment(.leading)
            }
            if !pictures.isEmpty {
                PictureGrid(pictures: pictures, host: model.pictureHost, alignment: .leading, whole: true) {
                    model.show($0, among: pictures)
                }
            }
            ForEach(Array(files.files.enumerated()), id: \.offset) { _, path in
                FileChip(path: path)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A file on the Mac that a message names, by its name: it is there, not here.
struct FileChip: View {
    let path: String

    var body: some View {
        let name = URL(fileURLWithPath: path).lastPathComponent
        Label(name, systemImage: "doc")
            .textStyle(.footnote, weight: .medium)
            .foregroundStyle(.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.fillMuted, in: .capsule)
            .accessibilityLabel("Attachment: \(name)")
    }
}
