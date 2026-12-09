import AeonCore
import SwiftUI

/// A picture of the Mac's in a sheet, at its own size up to the window's, with Close. One that
/// came with others goes to them by the arrows, and the bar under it says which it is.
struct PictureViewer: View {
    /// The picture opened.
    let key: PictureKey
    let host: RemoteHost
    /// The pictures it came with, itself among them; none for a picture alone.
    var among: [PictureItem] = []
    @Environment(\.dismiss) private var dismiss
    /// The picture gone to, once one was.
    @State private var paged: PictureKey?

    /// The picture shown.
    private var current: PictureKey { paged ?? key }

    /// The pictures to go through: those it came with, or itself alone.
    private var pages: [PictureKey] {
        let keys = among.map(\.key)
        return keys.count > 1 && keys.contains(key) ? keys : [key]
    }

    var body: some View {
        let pages = self.pages
        let index = pages.firstIndex(of: current) ?? 0
        let name = among.first { $0.key == current }?.name
        VStack(spacing: 0) {
            // A view of its own for each picture: what the one before loaded, or failed to, isn't
            // this one's.
            PictureView(key: current, host: host, fill: false)
                .id(current)
                .frame(minWidth: 480, maxWidth: 1200, minHeight: 320, maxHeight: 900)
            if pages.count > 1 || name != nil {
                HStack(spacing: 12) {
                    if pages.count > 1 {
                        Button("Back", systemImage: "chevron.left") { paged = pages[index - 1] }
                            .labelStyle(.iconOnly)
                            .disabled(index == 0)
                            .keyboardShortcut(.leftArrow, modifiers: [])
                    }
                    VStack(spacing: 1) {
                        if let name {
                            Text(verbatim: name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if pages.count > 1 {
                            Text("\(index + 1) of \(pages.count)")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.inkSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    if pages.count > 1 {
                        Button("Next", systemImage: "chevron.right") { paged = pages[index + 1] }
                            .labelStyle(.iconOnly)
                            .disabled(index == pages.count - 1)
                            .keyboardShortcut(.rightArrow, modifiers: [])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
            }
        }
    }
}
