import SwiftUI

/// The window's own colors, as the design's macOS page names them (`--win`, `--side`, `--sel`…);
/// the rest of the palette is the iPhone's (`Palette.swift`).
extension ShapeStyle where Self == Color {
    /// The window behind the chat.
    static var macWindow: Color { Color(light: 0xFFFFFF, dark: 0x1E1E1E) }
    /// A selected row of the sidebar.
    static var macSelection: Color { Color(light: 0x000000, 0.075, dark: 0xFFFFFF, 0.1) }
    /// A row under the pointer.
    static var macHover: Color { Color(light: 0x000000, 0.045, dark: 0xFFFFFF, 0.06) }
    /// A key's cap beside the command it does: ⌘N.
    static var macKey: Color { Color(light: 0x000000, 0.06, dark: 0xFFFFFF, 0.1) }
    /// A card over the chat, a menu.
    static var macCard: Color { Color(light: 0xFFFFFF, dark: 0x2A2A2D) }
    /// Code and a command's output.
    static var macCode: Color { Color(light: 0xF5F5F7, dark: 0x262628) }
}

/// The window's measures, as the design has them.
enum MacMetrics {
    /// The chat's column: lines longer than this read badly.
    static let column: CGFloat = 680
    static let sidebar: CGFloat = 256
    static let inspector: CGFloat = 300
}

/// A key or a chord beside what it does, as the design draws them: `⌘N` in a light cap.
struct KeyCap: View {
    let keys: String

    var body: some View {
        Text(verbatim: keys)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.inkSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.macKey, in: .rect(cornerRadius: 4))
    }
}
