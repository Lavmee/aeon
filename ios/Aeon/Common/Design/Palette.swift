import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The app's palette, as the v2 design has it: iOS's own surfaces, but quieter. Blue only on what
/// acts, gray for what serves, a status color only where something needs you; text everywhere at
/// 4.5:1 at least. The names say what each color is for.
extension ShapeStyle where Self == Color {
    // MARK: Surfaces

    /// Screen background: the drawer, search.
    static var canvas: Color { System.background }
    /// The chat's page, as ForeskoChatSDK paints it: almost black in the dark rather than black,
    /// against the smear white text leaves on an OLED screen. On the Mac, the window's own.
    static var chatPage: Color {
        #if os(iOS)
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark && traits.userInterfaceLevel != .elevated
                ? UIColor(hex: 0x0B0B0C)
                : .systemBackground.resolvedColor(with: traits)
        })
        #else
        System.background
        #endif
    }
    /// Your message, cards, the composer.
    static var surface: Color { System.secondaryBackground }
    /// A secondary button on a surface: "Deny", "Copy".
    static var surfaceRaised: Color { System.gray5 }
    /// A card over the chat, as a menu's: white in the light, raised gray in the dark.
    static var popover: Color { Color(light: 0xFFFFFF, dark: 0x2C2C2E) }
    /// Chips, the open session in the list, the selected row.
    static var fillMuted: Color { System.tertiaryFill }
    /// A recessed panel inside a card: a tool's input or output.
    static var fillInset: Color { System.tertiaryFill }
    /// Settings' page, and its cards on it.
    static var grouped: Color { System.groupedBackground }
    static var groupedCard: Color { System.secondaryGroupedBackground }

    // MARK: Ink

    static var ink: Color { System.label }
    /// Second lines, steps, placeholders: darker than the system's, at 5.2:1.
    static var inkSecondary: Color { Color(light: 0x6C6C70, dark: 0xA1A1A6) }
    static var inkMuted: Color { Color(light: 0x6C6C70, dark: 0xA1A1A6) }
    /// Chevrons and switched-off icons only: too light for text.
    static var inkFaint: Color { System.tertiaryLabel }

    // MARK: Lines

    static var line: Color { System.separator }
    static var rule: Color { System.separator }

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

    // MARK: Agents

    /// Claude Code's sessions: terracotta, apart from the accent's blue and the status colors.
    static var agentClaude: Color { Color(light: 0xC2603D, dark: 0xE8916B) }
    static var agentClaudeInk: Color { Color(light: 0xA0431B, dark: 0xF2A788) }
    static var agentClaudeSoft: Color { Color(light: 0xC2603D, 0.14, dark: 0xE8916B, 0.2) }
    static var agentCodex: Color { Color(light: 0x077F55, dark: 0x59DAA8) }
    static var agentCodexInk: Color { Color(light: 0x006443, dark: 0x86E5BE) }
    static var agentCodexSoft: Color { Color(light: 0x077F55, 0.13, dark: 0x59DAA8, 0.18) }
    /// DeepSeek Harness's sessions: teal.
    static var agentDsh: Color { Color(light: 0x0B8C98, dark: 0x36C6D1) }
    static var agentDshInk: Color { Color(light: 0x066672, dark: 0x5DD5DE) }
    static var agentDshSoft: Color { Color(light: 0x0B8C98, 0.13, dark: 0x36C6D1, 0.18) }
    /// Antigravity's sessions: indigo.
    static var agentAntigravity: Color { Color(light: 0x5B5BD6, dark: 0x8E8EF8) }
    static var agentAntigravityInk: Color { Color(light: 0x4343B5, dark: 0xA9A9FF) }
    static var agentAntigravitySoft: Color { Color(light: 0x5B5BD6, 0.13, dark: 0x8E8EF8, 0.18) }

    // MARK: Diffs

    static var diffAdded: Color { Color(light: 0x34C759, dark: 0x30D158).opacity(0.15) }
    static var diffRemoved: Color { Color(light: 0xFF3B30, dark: 0xFF453A).opacity(0.13) }

    // MARK: Data

    /// The parts of the context window, as its bar splits it: told apart by lightness too.
    static var vizSystem: Color { Color(light: 0x6A4CE2, dark: 0x9887EF) }
    static var vizTools: Color { Color(light: 0x00B894, dark: 0x00A888) }
    static var vizMessages: Color { Color(light: 0x0066D6, dark: 0x338CED) }
}

/// The colors the palette takes from the system. On the iPhone they are iOS's own; the Mac's own
/// are a window's chrome, grayer than the design, so there they are the design's for macOS.
private enum System {
    #if os(iOS)
    static var background: Color { Color(.systemBackground) }
    static var secondaryBackground: Color { Color(.secondarySystemBackground) }
    static var gray5: Color { Color(.systemGray5) }
    static var tertiaryFill: Color { Color(.tertiarySystemFill) }
    static var groupedBackground: Color { Color(.systemGroupedBackground) }
    static var secondaryGroupedBackground: Color { Color(.secondarySystemGroupedBackground) }
    static var label: Color { Color(.label) }
    static var tertiaryLabel: Color { Color(.tertiaryLabel) }
    static var separator: Color { Color(.separator) }
    #else
    static var background: Color { Color(light: 0xFFFFFF, dark: 0x1E1E1E) }
    static var secondaryBackground: Color { Color(light: 0xF2F2F7, dark: 0x2C2C2E) }
    static var gray5: Color { Color(light: 0xE5E5EA, dark: 0x3A3A3C) }
    static var tertiaryFill: Color { Color(light: 0x767680, 0.12, dark: 0x767680, 0.24) }
    static var groupedBackground: Color { Color(light: 0xF2F2F7, dark: 0x000000) }
    static var secondaryGroupedBackground: Color { Color(light: 0xFFFFFF, dark: 0x1C1C1E) }
    static var label: Color { Color(nsColor: .labelColor) }
    static var tertiaryLabel: Color { Color(nsColor: .tertiaryLabelColor) }
    static var separator: Color { Color(light: 0x3C3C43, 0.14, dark: 0x545458, 0.5) }
    #endif
}

extension Color {
    /// A color of the design that the system has no name for, in light and in dark.
    init(light: UInt32, _ lightOpacity: Double = 1, dark: UInt32, _ darkOpacity: Double = 1) {
        #if os(iOS)
        self.init(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(hex: dark, alpha: darkOpacity)
                : UIColor(hex: light, alpha: lightOpacity)
        })
        #else
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkOpacity)
                : NSColor(hex: light, alpha: lightOpacity)
        })
        #endif
    }
}

#if os(iOS)
private extension UIColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
#else
private extension NSColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
#endif
