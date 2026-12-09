import AeonCore
import SwiftUI

/// A message's pictures: one at its proportions, several as a grid of tiles. Yours stand at the
/// trailing edge as squares three across. Those Claude gave you stand at the leading edge whole,
/// as tiles at the proportions most of them have: a square would cut every screenshot of a set.
/// Their size never waits for the bytes (the Mac tells a picture's size with its line), so the
/// message's height is known before they load.
struct PictureGrid: View {
    let pictures: [PictureItem]
    let host: RemoteHost
    var alignment: HorizontalAlignment = .trailing
    /// Tiles at the pictures' proportions rather than squares.
    var whole = false
    let onOpen: (PictureKey) -> Void

    /// One picture fits in this box; one of unknown proportions fills it as a square.
    private static let box = CGSize(width: 240, height: 280)
    /// How wide the grid is: three squares and the gaps between them.
    private static let width: CGFloat = 296
    private static let gap: CGFloat = 4

    var body: some View {
        if pictures.count == 1, let picture = pictures.first {
            tile(picture, size: Self.size(of: picture.aspect))
        } else {
            let tiles = whole ? Self.wholeTiles(for: pictures) : (across: 3, size: CGSize(width: 96, height: 96))
            VStack(alignment: alignment, spacing: Self.gap) {
                ForEach(Array(stride(from: 0, to: pictures.count, by: tiles.across)), id: \.self) { start in
                    HStack(spacing: Self.gap) {
                        ForEach(pictures[start..<min(start + tiles.across, pictures.count)]) { tile($0, size: tiles.size) }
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

    /// The tiles of pictures shown whole: at the proportions in the middle of theirs, three across
    /// for upright pictures and two for wide ones, no taller than a phone's screen at that width
    /// and no lower than a finger. A picture of other proportions fills its tile.
    private static func wholeTiles(for pictures: [PictureItem]) -> (across: Int, size: CGSize) {
        let aspects = pictures.compactMap(\.aspect).sorted()
        guard !aspects.isEmpty else { return (across: 3, size: CGSize(width: 96, height: 96)) }
        let aspect = aspects[aspects.count / 2]
        let across = aspect > 1.2 ? 2 : 3
        let width = (Self.width - gap * CGFloat(across - 1)) / CGFloat(across)
        return (across: across, size: CGSize(width: width, height: min(max(width / aspect, 72), 208)))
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
