import AeonCore
import SwiftUI

/// The window's sidebar: which Mac and, where it serves more than one, whose sessions; a new
/// session and search; then the agent's sessions that need you, the pinned ones and those of each
/// folder, a row each with only its name, as on the iPhone; at the bottom Claude Code's week limit.
/// Each agent's sessions are a page of their own, sliding under what stays as the agent changes.
struct Sidebar: View {
    @Binding var pane: Pane?
    let search: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                NodeBar()
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                SidebarAction("New Session", systemImage: "square.and.pencil", keys: "⌘N", isCurrent: isNew) {
                    pane = .new(folder: nil)
                }
                .disabled(isOffline)
                SidebarAction("Search", systemImage: "magnifyingglass", keys: "⌘K", action: search)
                if case .failed(let message) = app.connection {
                    OfflineNote(message: app.isUnreachable ? nil : message, since: app.lastRefreshAt) {
                        Task { await app.refresh() }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                }
            }
            .padding(.bottom, 2)
            AgentPager(agents: app.listedAgents, shown: app.shownAgent, gap: 16) { agent in
                SidebarPage(agent: agent, pane: $pane)
            }
        }
        .pinFailureAlert()
        // The agents the chips offer: a window opened first knows them from here.
        .task(id: app.currentHostId) {
            guard let hostId = app.currentHostId, let remote = app.remote else { return }
            await AgentCatalog.shared.refresh(hostId: hostId, host: remote)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The subscription's limits are Claude Code's: they leave with its page.
            VStack(spacing: 0) {
                if showsFirstAgent, let week = app.limits?.windows.first(where: { $0.kind == "seven_day" }) {
                    // Over the list's end: the rows go under it, not through it.
                    WeekLimit(window: week)
                        .background(.bar)
                        .overlay(alignment: .top) { Divider() }
                        .transition(reduceMotion ? .opacity : .offset(x: -24).combined(with: .opacity))
                }
            }
            .clipped()
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3), value: showsFirstAgent)
        }
    }

    private var showsFirstAgent: Bool {
        app.shownAgent == nil || app.shownAgent == AgentCatalog.shared.agents(hostId: app.currentHostId).first?.id
    }

    private var isOffline: Bool {
        if case .failed = app.connection { true } else { false }
    }

    private var isNew: Bool {
        if case .new? = pane { true } else { false }
    }
}

/// A command over the sessions, with its keys: New Session, Search. It stays as the agent's pages
/// slide, lit while its pane is open.
private struct SidebarAction: View {
    let title: LocalizedStringKey
    let systemImage: String
    let keys: String
    var isCurrent = false
    let action: () -> Void
    @State private var isHovered = false

    init(_ title: LocalizedStringKey, systemImage: String, keys: String, isCurrent: Bool = false,
         action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.keys = keys
        self.isCurrent = isCurrent
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 13))
                    .frame(width: 16)
                    .foregroundStyle(.inkSecondary)
                Text(title)
                    .font(.system(size: 13, weight: isCurrent ? .medium : .regular))
                    .foregroundStyle(.ink)
                Spacer(minLength: 4)
                KeyCap(keys: keys)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(isCurrent ? Color.macSelection : isHovered ? Color.macHover : .clear, in: .rect(cornerRadius: 8))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .padding(.horizontal, 8)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// An agent's page of the sidebar: its sessions in their sections, rows of the window's one
/// selection.
private struct SidebarPage: View {
    let agent: String?
    @Binding var pane: Pane?
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Worked out once per drawing, not per row.
        let sections = SidebarSections(app, agent: agent)
        List(selection: $pane) {
            if !sections.waiting.isEmpty {
                Section("Needs You") {
                    ForEach(sections.waiting) { row($0, attention: .waiting) }
                }
            }
            if !sections.pinned.isEmpty {
                Section("Pinned") {
                    ForEach(sections.pinned) {
                        row($0, attention: sections.attention[$0.id] ?? .none, depth: sections.pinnedDepths[$0.id] ?? 0)
                    }
                }
            }
            ForEach(sections.folders) { folder in
                Section(folder.name) {
                    ForEach(folder.sessions) { row($0, attention: sections.attention[$0.id] ?? .none) }
                }
            }
            if app.hasMoreSessions {
                // Seen when the end comes into view: the next page is asked for then.
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .task(id: app.sessions.count) { await app.loadMoreSessions() }
            }
        }
        .listStyle(.sidebar)
    }

    /// - Parameter depth: how many sessions up the one it was started from is, in the Pinned section.
    private func row(_ session: SessionInfo, attention: SessionAttention, depth: Int = 0) -> some View {
        let route = SessionRoute(session, hostId: app.currentHostId ?? "")
        return SessionRow(session: session, isCompact: true, attention: attention, isLive: app.connection == .connected,
                          unsent: app.unsent(for: session), ranWhenLost: app.ranWhenLost(session))
            .padding(.leading, 14 * CGFloat(depth))
            .tag(Pane.session(route))
            .contextMenu {
                Button("Open in New Window") { openWindow(value: route) }
                PinButton(session: session)
                if let cwd = session.cwd {
                    Button("Copy Folder Path") { Pasteboard.copy(cwd) }
                }
            }
    }
}

/// The sidebar's sections of an agent's sessions, in the order it shows them: the sessions that
/// need you, the pinned ones, then each folder's other sessions, a working one with its dot. A
/// pinned session stays pinned whatever its state, its mark telling it. ⌥⌘↑ and ⌥⌘↓ go through
/// them in the same order.
@MainActor
struct SidebarSections {
    let attention: [String: SessionAttention]
    let waiting: [SessionInfo]
    let pinned: [SessionInfo]
    /// How far each pinned one is indented: as in the desktop's section, a session started from a
    /// pinned one is under it.
    let pinnedDepths: [String: Int]
    /// Each folder with only its sessions not in the sections above.
    let folders: [ProjectGroup]

    /// - Parameter agent: whose sessions; none on a Mac of one agent.
    init(_ app: AppModel, agent: String?) {
        let sessions = app.sessions.filter { app.isOf(agent, $0) }
        let attention = Dictionary(sessions.map { ($0.id, app.attention(for: $0)) }, uniquingKeysWith: { a, _ in a })
        self.attention = attention
        waiting = sessions.filter { !$0.isPinned && attention[$0.id] == .waiting }
        pinned = sessions.filter(\.isPinned).sorted { ($0.pinned ?? .max) < ($1.pinned ?? .max) }
        pinnedDepths = pinned.pinnedDepths()
        // A session that needs you or is pinned is in its section above, not twice.
        folders = app.groups(of: agent).compactMap { group in
            let rest = group.sessions.filter { !$0.isPinned && attention[$0.id] != .waiting }
            return rest.isEmpty ? nil : ProjectGroup(id: group.id, name: group.name, sessions: rest)
        }
    }

    /// Every session, top to bottom.
    var order: [SessionInfo] {
        waiting + pinned + folders.flatMap(\.sessions)
    }
}

/// Which Mac or server the sessions are of, and where it serves more than one agent, whose: the
/// computer, then a chip for each agent, the picked one filled with its color and another with a
/// dot while its sessions need you. The fill moves to the agent picked as its page slides in.
private struct NodeBar: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumb

    var body: some View {
        let agents = AgentCatalog.shared.agents(hostId: app.currentHostId)
        if agents.count > 1, let shown = app.shownAgent {
            HStack(spacing: 2) {
                HostMenu()
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                Rectangle()
                    .fill(.line)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 2)
                HStack(spacing: 2) {
                    ForEach(agents) { agent in
                        AgentChip(agent: agent, isPicked: agent.id == shown, waiting: app.waitingSessions(of: agent.id),
                                  thumb: reduceMotion ? nil : thumb) {
                            app.show(agent: agent.id)
                        }
                    }
                }
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3), value: shown)
            }
            .padding(2)
            .background(.fillMuted, in: .rect(cornerRadius: 9))
        } else {
            HostMenu()
                .padding(.horizontal, 8)
                .frame(minHeight: 30)
        }
    }
}

/// An agent in the computer's bar: its letters, on its color when its sessions are shown.
private struct AgentChip: View {
    let agent: AgentInfo
    let isPicked: Bool
    /// How many of its sessions need you: a dot on it while another agent is shown.
    let waiting: Int
    /// Where the fill moves between chips; none under Reduce Motion.
    let thumb: Namespace.ID?
    let pick: () -> Void
    @State private var isHovered = false

    var body: some View {
        let style = AgentStyle(agent.id)
        Button(action: pick) {
            Text(verbatim: agent.shortName)
                .font(.system(size: 11, weight: .bold))
                .tracking(0.33)
                .foregroundStyle(isPicked ? style.onFill : isHovered ? Color.ink : Color.inkSecondary)
                .padding(.horizontal, 6)
                .frame(minWidth: 40, minHeight: 26)
                .background {
                    if isPicked {
                        if let thumb {
                            RoundedRectangle(cornerRadius: 7).fill(style.fill).matchedGeometryEffect(id: "thumb", in: thumb)
                        } else {
                            RoundedRectangle(cornerRadius: 7).fill(style.fill).transition(.opacity)
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if waiting > 0, !isPicked {
                        Circle()
                            .fill(.waiting)
                            .frame(width: 8, height: 8)
                            .padding(2)
                            .accessibilityHidden(true)
                            // It shows once the fill has left, with a little spring.
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.3).combined(with: .opacity)
                                    .animation(.spring(duration: 0.3, bounce: 0.45).delay(0.15)),
                                removal: .opacity.animation(.easeOut(duration: 0.15))))
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isPicked)
        .onHover { isHovered = $0 }
        .help(agent.productName)
        .accessibilityLabel(Text(verbatim: agent.productName))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
        .accessibilityValue(waiting > 0 && !isPicked ? String(localized: "\(waiting) need you") : "")
    }
}

/// Which Mac or server the sessions are of, with whether it answers; a menu of the others, and of
/// connecting another.
private struct HostMenu: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            ForEach(app.hosts) { host in
                Toggle(isOn: Binding(get: { host.id == app.currentHostId }, set: { if $0 { app.select(hostId: host.id) } })) {
                    Text(host.name)
                }
            }
            Divider()
            Button("Connect a Mac or Server") { openWindow(id: PairingWindow.id) }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(dot)
                    .frame(width: 8, height: 8)
                Text(app.host?.name ?? "Mac")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.inkSecondary)
            }
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text("Computer: \(app.host?.name ?? "Mac")"))
    }

    private var dot: Color {
        switch app.connection {
        case .connected: .success
        case .failed: .inkFaint
        default: .waiting
        }
    }
}

/// Over the list while the Mac doesn't answer: that it doesn't, how old the list is, and a try
/// again now.
private struct OfflineNote: View {
    let message: String?
    let since: Date?
    let retry: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Can't reach \(app.host?.word ?? "Mac") · reconnecting…")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.ink)
            if let message {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.inkSecondary)
            }
            if let since {
                Text("Showing the saved list · \(since.formatted(date: .omitted, time: .shortened))")
            }
            Button("Retry", action: retry)
                .buttonStyle(.link)
                .font(.system(size: 12, weight: .medium))
        }
        .font(.system(size: 12))
        .foregroundStyle(.inkSecondary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.macWindow, in: .rect(cornerRadius: 10))
    }
}

/// The week's limit under the list, as a figure and a bar.
private struct WeekLimit: View {
    let window: LimitWindow

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text("Week")
                Spacer()
                Text(verbatim: "\(Int(window.usedPercent.rounded())) %")
                    .monospacedDigit()
            }
            .font(.system(size: 11))
            .foregroundStyle(.inkSecondary)
            GeometryReader { size in
                Capsule()
                    .fill(.fillMuted)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(window.usedPercent >= 85 ? LimitWindow.color(window.usedPercent) : Color.inkSecondary)
                            .frame(width: size.size.width * min(1, window.usedPercent / 100))
                    }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LimitWindow.spoken(String(localized: "Weekly limit"), window, now: .now))
    }
}
