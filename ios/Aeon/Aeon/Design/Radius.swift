import CoreGraphics

/// Corner radii of the design: cards, grouped lists, message bubbles, tiles.
enum Radius {
    /// Large cards and bottom panels.
    static let card: CGFloat = 28
    /// Grouped lists and inline cards in chat.
    static let group: CGFloat = 24
    static let bubble: CGFloat = 22
    /// The corner a bubble points from.
    static let bubbleTail: CGFloat = 6
    static let tile: CGFloat = 14
    static let tileSmall: CGFloat = 12
}
