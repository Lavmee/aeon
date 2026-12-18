import AeonCore
import SwiftUI

/// The colors that tell an agent's sessions apart. A square of the agent's color marks the agent,
/// as a circle marks a state, so the two never read as one; the accent's blue stays on what acts.
/// An agent the app has no colors for is gray.
struct AgentStyle {
    let color: Color
    /// Its words on `soft`.
    let ink: Color
    let soft: Color
    /// A picked agent's chip: its ink in the light, its own color in the dark.
    let fill: Color
    /// Words on `fill`: white in the light, black in the dark.
    let onFill = Color(light: 0xFFFFFF, dark: 0x000000)

    /// The style of the agent of this id; none is the Mac's first, Claude Code.
    init(_ agent: String?) {
        switch agent {
        case nil, "claude":
            (color, ink, soft) = (.agentClaude, .agentClaudeInk, .agentClaudeSoft)
            fill = Color(light: 0xA0431B, dark: 0xE8916B)
        case "codex":
            (color, ink, soft) = (.agentCodex, .agentCodexInk, .agentCodexSoft)
            fill = Color(light: 0x006443, dark: 0x59DAA8)
        case "dsh":
            (color, ink, soft) = (.agentDsh, .agentDshInk, .agentDshSoft)
            fill = Color(light: 0x066672, dark: 0x36C6D1)
        case "antigravity":
            (color, ink, soft) = (.agentAntigravity, .agentAntigravityInk, .agentAntigravitySoft)
            fill = Color(light: 0x4343B5, dark: 0x8E8EF8)
        default:
            (color, ink, soft) = (.inkSecondary, .inkSecondary, .fillMuted)
            fill = .inkSecondary
        }
    }
}

/// A square of the agent's color, alone where its name is said beside it.
struct AgentSwatch: View {
    let agent: String?
    var size: CGFloat = 7

    var body: some View {
        RoundedRectangle(cornerRadius: size * 2 / 7)
            .fill(AgentStyle(agent).color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A session's agent as a tag: its square and its product's name, on its soft color.
struct AgentTag: View {
    enum Size {
        /// Under a window's title on the Mac.
        case title
        /// Under a chat's title on the iPhone; in the session panel on the Mac.
        case regular
        /// In the session panel on the iPhone.
        case large
    }

    let agent: String?
    let name: String
    var size = Size.regular

    var body: some View {
        let style = AgentStyle(agent)
        let metrics = metrics
        HStack(spacing: metrics.gap) {
            AgentSwatch(agent: agent, size: metrics.swatch)
            Text(verbatim: name)
                .font(metrics.font)
                .lineLimit(1)
        }
        .foregroundStyle(style.ink)
        .padding(.leading, metrics.leading)
        .padding(.trailing, metrics.leading + 1)
        .frame(minHeight: metrics.height)
        .background(Capsule().fill(style.soft))
        .fixedSize()
    }

    private var metrics: (font: Font, swatch: CGFloat, gap: CGFloat, leading: CGFloat, height: CGFloat) {
        switch size {
        case .title:
            (.system(size: 11, weight: .semibold), 6, 4, 4, 16)
        case .regular:
            #if os(iOS)
            (.caption.weight(.semibold), 7, 4, 5, 18)
            #else
            (.system(size: 12, weight: .semibold), 7, 4, 5, 18)
            #endif
        case .large:
            (.subheadline.weight(.semibold), 9, 7, 9, 26)
        }
    }
}
