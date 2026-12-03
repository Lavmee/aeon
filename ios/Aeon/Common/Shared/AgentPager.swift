import SwiftUI

/// A page for each of a Mac's agents, side by side in their chips' order with the shown one in
/// view: the drawer's and the sidebar's lists, the new session's places. Picking another agent
/// slides them as pages, the leaving one out and the new one in from the side its chip is on, with
/// a gap between them; a pick during the slide turns it back from where it is. Each page keeps its
/// own scroll. Under Reduce Motion they cross-fade instead.
struct AgentPager<Page: View>: View {
    /// The agents in their chips' order: one of none while the Mac serves one agent.
    let agents: [String?]
    let shown: String?
    /// Between the pages as they slide.
    var gap: CGFloat = 24
    @ViewBuilder let page: (String?) -> Page
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(macOS)
    private static var duration: Double { 0.3 }
    #else
    private static var duration: Double { 0.4 }
    #endif

    var body: some View {
        let index = agents.firstIndex(of: shown) ?? 0
        if agents.count < 2 {
            page(agents.first ?? nil)
        } else if reduceMotion {
            ZStack {
                ForEach(agents.indices, id: \.self) { i in
                    page(agents[i])
                        .opacity(i == index ? 1 : 0)
                        .modifier(Away(isAway: i != index))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: index)
        } else {
            GeometryReader { proxy in
                let width = proxy.size.width
                HStack(spacing: gap) {
                    ForEach(agents.indices, id: \.self) { i in
                        page(agents[i])
                            .frame(width: width)
                            .modifier(Away(isAway: i != index))
                    }
                }
                .offset(x: -CGFloat(index) * (width + gap))
                .animation(.smooth(duration: Self.duration), value: index)
            }
            .clipped()
        }
    }

    /// A page out of view takes no touches and isn't read out.
    private struct Away: ViewModifier {
        let isAway: Bool

        func body(content: Content) -> some View {
            content
                .allowsHitTesting(!isAway)
                .accessibilityHidden(isAway)
        }
    }
}

/// Where an agent's view goes and comes from as another agent is picked: the first agent's from the
/// leading side, the last's from the trailing one, as their chips sit. The composer's mode and
/// model come and go 8 points that way, fading.
enum AgentSide {
    /// -1 for the first of several agents, 1 for the last, 0 between them or for a Mac of one.
    static func of(_ agent: String?, in agents: [String?]) -> CGFloat {
        guard agents.count > 1, let i = agents.firstIndex(of: agent) else { return 0 }
        let middle = CGFloat(agents.count - 1) / 2
        return CGFloat(i) < middle ? -1 : CGFloat(i) > middle ? 1 : 0
    }

    static func transition(_ side: CGFloat) -> AnyTransition {
        .offset(x: side * 8).combined(with: .opacity)
    }
}
