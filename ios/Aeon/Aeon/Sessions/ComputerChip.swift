import AeonCore
import SwiftUI

/// Which Mac's sessions these are, and the others to switch to: a chip with a dot for the link.
/// Where the Mac serves several agents, the chip goes on with a segment for each, and picking one
/// shows its sessions in the drawer and starts a new session with it. The drawer and the new
/// session share it, so the pick is the same in both.
struct ComputerChip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumb
    @State private var isAddingMac = false

    var body: some View {
        let agents = AgentCatalog.shared.agents(hostId: model.currentHostId)
        Group {
            if agents.count > 1 {
                HStack(spacing: 0) {
                    hostMenu(leading: 11, trailing: 10)
                    Rectangle()
                        .fill(Color.line)
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 3)
                        .accessibilityHidden(true)
                    HStack(spacing: 2) {
                        ForEach(agents) { agent in
                            AgentSegment(agent: agent, isPicked: model.shownAgent == agent.id,
                                         waiting: model.waitingSessions(of: agent.id), thumb: reduceMotion ? nil : thumb) {
                                model.show(agent: agent.id)
                            }
                        }
                    }
                    // The fill moves under the picked agent as the pages slide; under Reduce
                    // Motion it fades from one to the other.
                    .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35), value: model.shownAgent)
                }
                .padding(2)
                .background(.fillMuted, in: .capsule)
                .sensoryFeedback(.selection, trigger: model.shownAgent)
            } else {
                hostMenu(leading: 12, trailing: 12)
                    .background(.fillMuted, in: .capsule)
            }
        }
        .sheet(isPresented: $isAddingMac) {
            NavigationStack {
                PairingView { isAddingMac = false }
                    .toolbar {
                        Button(role: .close) { isAddingMac = false }
                    }
            }
        }
    }

    private func hostMenu(leading: CGFloat, trailing: CGFloat) -> some View {
        Menu {
            Picker("Computer", selection: Binding(get: { model.currentHostId ?? "" }, set: { model.select(hostId: $0) })) {
                ForEach(model.hosts) { host in
                    Label(host.name, systemImage: host.isMac ? "laptopcomputer" : "server.rack").tag(host.id)
                }
            }
            Button("Connect Another Mac or Server", systemImage: "plus") { isAddingMac = true }
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(model.connection == .connected ? Color.success : model.connection == .connecting ? Color.waiting : Color.inkSecondary)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(model.host?.name ?? "Mac")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.inkSecondary)
            }
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .frame(height: 32)
            .contentShape(.capsule)
        }
        .menuOrder(.fixed)
        .buttonStyle(.borderless)
        .accessibilityLabel("\(model.host?.name ?? ""), \(connectionWord). Switch or add a Mac or server")
    }

    private var connectionWord: String {
        switch model.connection {
        case .connected: String(localized: "connected")
        case .connecting: String(localized: "connecting")
        case .idle, .failed: String(localized: "offline")
        }
    }
}

/// An agent's segment in the computer's chip: its short name, on its color while its sessions are
/// the list's, and a dot when another agent's sessions need you. The fill is one for all
/// segments, moving to the picked one.
private struct AgentSegment: View {
    let agent: AgentInfo
    let isPicked: Bool
    let waiting: Int
    /// Where the fill moves between segments; none under Reduce Motion.
    let thumb: Namespace.ID?
    let pick: () -> Void

    var body: some View {
        let style = AgentStyle(agent.id)
        Button(action: pick) {
            Text(verbatim: agent.shortName)
                .font(.system(size: 13, weight: .bold))
                .tracking(0.26)
                .foregroundStyle(isPicked ? style.onFill : Color.inkSecondary)
                .padding(.horizontal, 10)
                .frame(minWidth: 48, minHeight: 32)
                .background {
                    if isPicked {
                        fill(style.fill)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if !isPicked, waiting > 0 {
                        Circle()
                            .fill(.waiting)
                            .frame(width: 9, height: 9)
                            .overlay { Circle().strokeBorder(Color.canvas, lineWidth: 1.5) }
                            .offset(x: -3, y: 3)
                            // It shows once the fill has left, with a little spring.
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.3).combined(with: .opacity)
                                    .animation(.spring(duration: 0.3, bounce: 0.45).delay(0.15)),
                                removal: .opacity.animation(.easeOut(duration: 0.15))))
                    }
                }
                // A thumb's height, the chip as it is drawn.
                .padding(.vertical, 6)
                .contentShape(.rect)
                .padding(.vertical, -6)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(verbatim: agent.productName))
        .accessibilityValue(waiting > 0 ? Text("\(waiting) need you") : Text(verbatim: ""))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    @ViewBuilder
    private func fill(_ color: Color) -> some View {
        if let thumb {
            Capsule().fill(color).matchedGeometryEffect(id: "thumb", in: thumb)
        } else {
            Capsule().fill(color).transition(.opacity)
        }
    }
}
