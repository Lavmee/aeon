import SwiftUI

/// The app's type: the system font on iOS's text styles, as in NewChat, so that it follows Dynamic
/// Type and Bold Text as the system's own apps do. The names say where each is used.
enum TextStyle: Sendable, CaseIterable {
    /// A screen's own title in its content.
    case title3
    /// A sheet's title.
    case headline
    /// The title inside a chat card.
    case cardTitle
    /// Buttons and names in headers.
    case label
    /// What you and Claude write.
    case bodyLarge
    /// Rows.
    case body
    case callout
    /// Subtitles.
    case footnote
    /// A label over a field.
    case overline
    /// Timestamps.
    case caption

    private var system: (style: Font.TextStyle, weight: Font.Weight) {
        switch self {
        case .title3: (.title2, .bold)
        case .headline: (.title3, .semibold)
        case .cardTitle: (.headline, .semibold)
        case .label: (.headline, .semibold)
        case .bodyLarge: (.body, .regular)
        case .body: (.body, .regular)
        case .callout: (.callout, .regular)
        case .footnote: (.footnote, .regular)
        case .overline: (.footnote, .semibold)
        case .caption: (.caption, .regular)
        }
    }

    func font(weight: Font.Weight? = nil) -> Font {
        .system(system.style, weight: weight ?? system.weight)
    }
}

extension View {
    /// Sets the font of a style from the type scale.
    func textStyle(_ style: TextStyle, weight: Font.Weight? = nil) -> some View {
        font(style.font(weight: weight))
    }
}
