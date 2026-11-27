import SwiftUI
import UIKit

/// The app's palette, as the v2 design has it: iOS's own surfaces, but quieter. Blue only on what
/// acts, gray for what serves, a status color only where something needs you; text everywhere at
/// 4.5:1 at least. The names say what each color is for.
extension ShapeStyle where Self == Color {
    // MARK: Surfaces

    /// Screen background: the drawer, search.
    static var canvas: Color { Color(.systemBackground) }
    /// The chat's page, as ForeskoChatSDK paints it: almost black in the dark rather than black,
    /// against the smear white text leaves on an OLED screen.
    static var chatPage: Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark && traits.userInterfaceLevel != .elevated
                ? UIColor(hex: 0x0B0B0C)
                : .systemBackground.resolvedColor(with: traits)
        })
    }
    /// Your message, cards, the composer.
    static var surface: Color { Color(.secondarySystemBackground) }
    /// A secondary button on a surface: "Отклонить", "Копировать".
    static var surfaceRaised: Color { Color(.systemGray5) }
    /// A card over the chat, as a menu's: white in the light, raised gray in the dark.
    static var popover: Color { Color(light: 0xFFFFFF, dark: 0x2C2C2E) }
    /// Chips, the open session in the list, the selected row.
    static var fillMuted: Color { Color(.tertiarySystemFill) }
    /// A recessed panel inside a card: a tool's input or output.
    static var fillInset: Color { Color(.tertiarySystemFill) }
    /// Settings' page, and its cards on it.
    static var grouped: Color { Color(.systemGroupedBackground) }
    static var groupedCard: Color { Color(.secondarySystemGroupedBackground) }

    // MARK: Ink

    static var ink: Color { Color(.label) }
    /// Second lines, steps, placeholders: darker than the system's, at 5.2:1.
    static var inkSecondary: Color { Color(light: 0x6C6C70, dark: 0xA1A1A6) }
    static var inkMuted: Color { Color(light: 0x6C6C70, dark: 0xA1A1A6) }
    /// Chevrons and switched-off icons only: too light for text.
    static var inkFaint: Color { Color(.tertiaryLabel) }

    // MARK: Lines

    static var line: Color { Color(.separator) }
    static var rule: Color { Color(.separator) }

    // MARK: Accent

    /// Links and icons that act: lighter in the dark, to read on it.
    static var accent: Color { Color(light: 0x0066D6, dark: 0x4DA3FF) }
    /// The main button's fill, with white on it at 5.4:1.
    static var accentFill: Color { Color(light: 0x0066D6, dark: 0x0A6CDB) }
    /// Behind what was found.
    static var accentSoft: Color { Color(light: 0x0066D6, dark: 0x0A84FF).opacity(0.14) }

    // MARK: Status

    /// Waiting for the user's "yes".
    static var waiting: Color { Color(light: 0xD97706, dark: 0xFF9F0A) }
    static var waitingSoft: Color { Color(light: 0xFF9500, dark: 0xFF9F0A).opacity(0.15) }
    static var waitingInk: Color { Color(light: 0x8A5300, dark: 0xFFB340) }
    static var success: Color { Color(light: 0x248A3D, dark: 0x30D158) }
    static var successSoft: Color { Color(light: 0x34C759, dark: 0x30D158).opacity(0.15) }
    static var successInk: Color { Color(light: 0x167A3D, dark: 0x30D158) }
    static var danger: Color { Color(light: 0xD70015, dark: 0xFF453A) }
    static var dangerSoft: Color { Color(light: 0xFF3B30, dark: 0xFF453A).opacity(0.14) }
    static var dangerInk: Color { Color(light: 0xC42B2E, dark: 0xFF6961) }
    /// Words of an error on `dangerSoft`.
    static var errorInk: Color { Color(light: 0x8F1F22, dark: 0xFF8A80) }
    static var partialSoft: Color { waitingSoft }
    static var partialInk: Color { waitingInk }

    // MARK: Diffs

    static var diffAdded: Color { Color(light: 0x34C759, dark: 0x30D158).opacity(0.15) }
    static var diffRemoved: Color { Color(light: 0xFF3B30, dark: 0xFF453A).opacity(0.13) }

    // MARK: Data

    /// The parts of the context window, as its bar splits it: told apart by lightness too.
    static var vizSystem: Color { Color(light: 0x6A4CE2, dark: 0x9887EF) }
    static var vizTools: Color { Color(light: 0x00B894, dark: 0x00A888) }
    static var vizMessages: Color { Color(light: 0x0066D6, dark: 0x338CED) }
}

private extension Color {
    /// A color of the design that the system has no name for, in light and in dark.
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
