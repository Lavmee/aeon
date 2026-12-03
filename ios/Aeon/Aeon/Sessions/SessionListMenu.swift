import AeonCore
import SwiftUI

/// The list of sessions: which Mac and, where it serves several agents, whose sessions, search, the
/// sessions that need you, those that work now, and those of each folder, a page at a time; at the
/// bottom a new session, Claude Code's limit when it is near, and the settings. In a navigation
/// stack of the drawer's, or in the iPad's sidebar.
///
/// While the app is in front, the Mac sends each change of the list, the drawer out or not: a
/// session started meanwhile is in the list by the time the drawer comes out. In the background it
/// asks for nothing.
struct SessionListMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let current: OpenChat
    let open: (OpenChat) -> Void
    /// The list can be seen: the drawer is open, or it is the iPad's sidebar.
    var isVisible = true
    @State private var isSearching = false
    @State private var showsSettings = false
    @State private var isAddingMac = false

    /// What the list watches: it starts over when any of it changes.
    private struct Watch: Equatable {
        let active: Bool
        let host: String?
    }

    var body: some View {
        // Worked out once per drawing, not per row and per comparison.
        let attention = Dictionary(model.sessions.map { ($0.id, model.attention(for: $0)) }, uniquingKeysWith: { a, _ in a })
        let shown = model.sessions.filter(model.isShown)
        List {
            hostRow
            if case .failed(let message) = model.connection {
                OfflineNotice(message: model.isUnreachable ? nil : message)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            // A pinned session stays where the desktop app's sidebar has it, its mark saying what
            // it waits for or does, rather than moving up and back as it works.
            let waiting = shown.filter { !$0.isPinned && attention[$0.id] == .waiting }
            let running = shown.filter { !$0.isPinned && attention[$0.id] == .running }
            let pinned = shown.filter(\.isPinned).sorted { ($0.pinned ?? .max) < ($1.pinned ?? .max) }
            // Sections' own headers stand far apart and stick; these are rows, close to theirs.
            if !waiting.isEmpty {
                header(String(localized: "Needs You"))
                ForEach(waiting) { session in
                    row(session, attention: .waiting, showsFolder: true)
                }
            }
            if !running.isEmpty {
                header(String(localized: "In Progress"))
                ForEach(running) { session in
                    row(session, attention: .running, showsFolder: true)
                }
            }
            if !pinned.isEmpty {
                // As in the desktop's section: a session started from a pinned one, under it.
                let depths = pinned.pinnedDepths()
                header(String(localized: "Pinned"))
                ForEach(pinned) { session in
                    row(session, attention: attention[session.id] ?? .none, showsFolder: true, depth: depths[session.id] ?? 0)
                }
            }
            ForEach(model.shownGroups) { group in
                // A session that needs you, runs or is pinned is in its section above, not twice.
                let resting = group.sessions.filter { !$0.isPinned && (attention[$0.id] ?? SessionAttention.none) == SessionAttention.none }
                if !resting.isEmpty {
                    header(group.name)
                    ForEach(resting) { session in
                        row(session, attention: .none)
                    }
                }
            }
            if model.hasMoreSessions {
                // Seen when the end comes into view: the next page is asked for then.
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .task(id: model.sessions.count) { await model.loadMoreSessions() }
            }
        }
        .listStyle(.plain)
        // iOS 26 makes a row at least 52 points; the drawer's are 44, two apart, as designed.
        .environment(\.defaultMinListRowHeight, 0)
        .tint(.primary)
        .animation(.easeOut(duration: 0.25), value: model.shownAgent)
        .overlay {
            if shown.isEmpty, !model.hasMoreSessions || model.sessions.isEmpty {
                if model.connection == .connecting {
                    ProgressView("Connecting to \(model.host?.word ?? "Mac")…")
                } else if model.connection == .connected {
                    NoSessions(hostName: model.host?.name ?? "Mac", hostWord: model.host?.word ?? "Mac",
                               hostedAgent: hostedAgentName) { open(.new(folder: nil)) }
                }
            }
        }
        .refreshable {
            await model.refresh()
        }
        .pinFailureAlert()
        .navigationTitle("Sessions")
        .toolbarTitleDisplayMode(.inlineLarge)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Search", systemImage: "magnifyingglass") { isSearching = true }
            }
            // With no sessions yet the list itself offers the first.
            if !(model.sessions.isEmpty && model.connection == .connected) {
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        open(.new(folder: nil))
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.pencil")
                            Text("New")
                                .fontWeight(.medium)
                        }
                    }
                    // Claude starts on the Mac: without it there is nothing to start.
                    .disabled(isOffline)
                }
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            // The limit shows here only near its end; the settings have it always. It is Claude
            // Code's subscription's, so another agent's list doesn't show it.
            if hostedAgentName == nil, let near = model.limits.flatMap(LimitWindow.nearest) {
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showsSettings = true
                    } label: {
                        HStack(spacing: 6) {
                            LimitRing(fraction: near.usedPercent / 100, color: LimitWindow.color(near.usedPercent))
                            Text("\(Int(near.usedPercent.rounded()))%")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(near.usedPercent >= 95 ? Color.dangerInk : Color.waitingInk)
                                .monospacedDigit()
                        }
                    }
                    .accessibilityLabel(LimitWindow.spoken(near.kind == "seven_day" ? String(localized: "Weekly limit") : String(localized: "5-hour limit"), near, now: .now))
                }
                ToolbarSpacer(.fixed, placement: .bottomBar)
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Settings", systemImage: "gearshape") { showsSettings = true }
            }
        }
        .fullScreenCover(isPresented: $isSearching) {
            SessionSearchScreen()
        }
        .fullScreenCover(isPresented: $showsSettings) {
            SettingsView()
        }
        .sheet(isPresented: $isAddingMac) {
            NavigationStack {
                PairingView { isAddingMac = false }
                    .toolbar {
                        Button(role: .close) { isAddingMac = false }
                    }
            }
        }
        .task(id: Watch(active: scenePhase == .active, host: model.currentHostId)) {
            guard scenePhase == .active else { return }
            await model.watchSessions()
        }
        // The Mac's agents, for the chip, before any session is opened.
        .task(id: model.currentHostId) {
            guard let hostId = model.currentHostId, let host = model.remote else { return }
            await AgentCatalog.shared.refresh(hostId: hostId, host: host)
        }
    }

    /// The shown agent's product where it isn't the Mac's first.
    private var hostedAgentName: String? {
        guard let shown = model.shownAgent, shown != AgentCatalog.shared.agents(hostId: model.currentHostId).first?.id else { return nil }
        return AgentCatalog.shared.product(shown, hostId: model.currentHostId)
    }

    /// Which Mac's sessions these are, and the others to switch to: a chip with a dot for the link.
    /// Where the Mac serves several agents, the chip goes on with a segment for each, and the list
    /// shows the picked one's sessions.
    @ViewBuilder
    private var hostRow: some View {
        let agents = AgentCatalog.shared.agents(hostId: model.currentHostId)
        Group {
            if agents.count > 1 {
                HStack(spacing: 0) {
                    hostMenu(height: 32, leading: 11, trailing: 10)
                    Rectangle()
                        .fill(Color.line)
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 3)
                        .accessibilityHidden(true)
                    ForEach(agents) { agent in
                        AgentSegment(agent: agent, isPicked: model.shownAgent == agent.id,
                                     waiting: model.waitingSessions(of: agent.id)) {
                            model.show(agent: agent.id)
                        }
                    }
                }
                .padding(2)
                .background(.fillMuted, in: .capsule)
            } else {
                hostMenu(height: 32, leading: 12, trailing: 12)
                    .background(.fillMuted, in: .capsule)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func hostMenu(height: CGFloat, leading: CGFloat, trailing: CGFloat) -> some View {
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
            .frame(height: height)
            .contentShape(.capsule)
        }
        .menuOrder(.fixed)
        .buttonStyle(.borderless)
        .accessibilityLabel("\(model.host?.name ?? ""), \(connectionWord). Switch or add a Mac or server")
    }

    private var isOffline: Bool {
        if case .failed = model.connection { return true }
        return false
    }

    private var connectionWord: String {
        switch model.connection {
        case .connected: String(localized: "connected")
        case .connecting: String(localized: "connecting")
        case .idle, .failed: String(localized: "offline")
        }
    }

    /// - Parameter depth: how many sessions up the one it was started from is, in the Pinned section.
    private func row(_ session: SessionInfo, attention: SessionAttention, showsFolder: Bool = false, depth: Int = 0) -> some View {
        Button {
            if let hostId = model.currentHostId {
                open(.session(SessionRoute(session, hostId: hostId)))
            }
        } label: {
            SessionRow(session: session, isCompact: true, attention: attention, showsFolder: showsFolder, animates: isVisible,
                       isLive: model.connection == .connected,
                       activity: attention == .running ? model.activity(for: session) : nil,
                       unsent: model.unsent(for: session), ranWhenLost: model.ranWhenLost(session))
        }
        .contextMenu { PinButton(session: session) }
        // 44 points a row, 2 between them: the highlight leaves a point above and below.
        .listRowInsets(EdgeInsets(top: 12, leading: 20 + 18 * CGFloat(depth), bottom: 12, trailing: 20))
        .listRowSeparator(.hidden)
        // The others clear: in the iPad's sidebar a row's own white would show on its glass.
        .listRowBackground(Self.highlight.opacity(session.id == current.sessionId ? 1 : 0))
    }

    /// A section's name over its sessions, on one line: the narrow drawer has no room for more.
    private func header(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.inkSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 2, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .accessibilityAddTraits(.isHeader)
    }

    /// Behind the open session: a rounded gray, as in NewChat's list.
    private static var highlight: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(.fillMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 1)
    }
}

/// Over the list while the Mac is away: that, how old the list is, and a try again now.
private struct OfflineNotice: View {
    @Environment(AppModel.self) private var model
    /// Why, when it is not the Mac being out of reach: it forgot this iPhone, say.
    let message: String?
    @State private var isRetrying = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                (isRetrying ? Text("Reconnecting…") : Text("Can't reach \(model.host?.word ?? "Mac")"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.waitingInk)
                Text(message ?? listAge)
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if isRetrying {
                WorkingDot(size: 11, column: 44, label: String(localized: "Reconnecting"))
                    .frame(height: 44)
            } else {
                Button("Retry") {
                    isRetrying = true
                    Task {
                        await model.refresh()
                        isRetrying = false
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.accent)
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
        .background(.waitingSoft, in: .rect(cornerRadius: 16, style: .continuous))
        .animation(.smooth(duration: 0.25), value: isRetrying)
    }

    /// `List as of 4:05 PM`, or of the day when older.
    private var listAge: String {
        guard let date = model.lastRefreshAt else { return String(localized: "Showing the saved list") }
        let when = Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated))
        return String(localized: "List as of \(when)")
    }
}

/// A Mac or a server with no sessions yet: where they will come from, and the first to start.
private struct NoSessions: View {
    let hostName: String
    let hostWord: String
    /// The product of the agent whose sessions the list shows, where it isn't the Mac's first.
    var hostedAgent: String?
    let start: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "apple.terminal")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.inkSecondary)
                .frame(width: 64, height: 64)
                .background(.surface, in: .rect(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            Text("No Sessions Yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.ink)
                .padding(.top, 20)
            Group {
                if let hostedAgent {
                    Text("Pick a folder on \(hostName) and write a task. \(hostedAgent) starts there, and its decisions come here.")
                } else {
                    Text("Sessions from \(hostName) will show up here: those started from the iPhone and those open in Terminal on \(hostWord).")
                }
            }
                .font(.subheadline)
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Button(action: start) {
                Label("Start a Session", systemImage: "square.and.pencil")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .frame(height: 44)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.top, 22)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 360)
    }
}

/// An agent's segment in the computer's chip: its short name, filled with its color when its
/// sessions are the list's, and a dot when another agent's sessions need you.
private struct AgentSegment: View {
    let agent: AgentInfo
    let isPicked: Bool
    let waiting: Int
    let pick: () -> Void

    var body: some View {
        let style = AgentStyle(agent.id)
        Button(action: pick) {
            Text(verbatim: agent.shortName)
                .font(.system(size: 13, weight: .bold))
                .tracking(0.26)
                .foregroundStyle(isPicked ? style.onFill : Color.inkSecondary)
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 32)
                .background(isPicked ? style.fill : .clear, in: .capsule)
                .overlay(alignment: .topTrailing) {
                    if !isPicked, waiting > 0 {
                        Circle()
                            .fill(.waiting)
                            .frame(width: 9, height: 9)
                            .overlay { Circle().strokeBorder(Color.canvas, lineWidth: 1.5) }
                            .offset(x: -3, y: 3)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                // A thumb's height, the chip as it is drawn.
                .padding(.vertical, 6)
                .contentShape(.rect)
                .padding(.vertical, -6)
        }
        .buttonStyle(.borderless)
        .animation(.easeInOut(duration: 0.2), value: isPicked)
        .animation(.smooth(duration: 0.25), value: waiting > 0)
        .accessibilityLabel(Text(verbatim: agent.productName))
        .accessibilityValue(waiting > 0 ? Text("\(waiting) need you") : Text(verbatim: ""))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}
