import AeonCore
import SwiftUI

/// The window's sidebar: which Mac, a new session and search, then the sessions that need you,
/// those that work and those of each folder, a row each with only its name, as on the iPhone; at
/// the bottom the week's limit.
struct Sidebar: View {
    @Binding var pane: Pane?
    let search: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Worked out once per drawing, not per row.
        let sections = SidebarSections(app)
        List(selection: $pane) {
            Section {
                HostMenu()
                actionRow("New Session", systemImage: "square.and.pencil", keys: "⌘N") { pane = .new(folder: nil) }
                    .disabled(isOffline)
                actionRow("Search", systemImage: "magnifyingglass", keys: "⌘K", action: search)
                if case .failed(let message) = app.connection {
                    OfflineNote(message: app.isUnreachable ? nil : message, since: app.lastRefreshAt) {
                        Task { await app.refresh() }
                    }
                }
            }
            if !sections.waiting.isEmpty {
                Section("Needs You") {
                    ForEach(sections.waiting) { row($0, attention: .waiting) }
                }
            }
            if !sections.running.isEmpty {
                Section("In Progress") {
                    ForEach(sections.running) { row($0, attention: .running) }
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
                    ForEach(folder.sessions) { row($0, attention: .none) }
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
        .pinFailureAlert()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let week = app.limits?.windows.first(where: { $0.kind == "seven_day" }) {
                // Over the list's end: the rows go under it, not through it.
                WeekLimit(window: week)
                    .background(.bar)
                    .overlay(alignment: .top) { Divider() }
            }
        }
    }

    private var isOffline: Bool {
        if case .failed = app.connection { true } else { false }
    }

    private func actionRow(_ title: LocalizedStringKey, systemImage: String, keys: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Label(title, systemImage: systemImage)
                Spacer(minLength: 4)
                KeyCap(keys: keys)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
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

/// The sidebar's sections, in the order it shows them: the sessions that need you, those that
/// work, the pinned ones, then each folder's other sessions. ⌥⌘↑ and ⌥⌘↓ go through them in the
/// same order.
@MainActor
struct SidebarSections {
    let attention: [String: SessionAttention]
    let waiting: [SessionInfo]
    let running: [SessionInfo]
    let pinned: [SessionInfo]
    /// How far each pinned one is indented: as in the desktop's section, a session started from a
    /// pinned one is under it.
    let pinnedDepths: [String: Int]
    /// Each folder with only its sessions not in the sections above.
    let folders: [ProjectGroup]

    init(_ app: AppModel) {
        let attention = Dictionary(app.sessions.map { ($0.id, app.attention(for: $0)) }, uniquingKeysWith: { a, _ in a })
        self.attention = attention
        waiting = app.sessions.filter { attention[$0.id] == .waiting }
        running = app.sessions.filter { !$0.isPinned && attention[$0.id] == .running }
        pinned = app.sessions.filter { $0.isPinned && attention[$0.id] != .waiting }
            .sorted { ($0.pinned ?? .max) < ($1.pinned ?? .max) }
        pinnedDepths = pinned.pinnedDepths()
        // A session that needs you, works or is pinned is in its section above, not twice.
        folders = app.groups.compactMap { group in
            let resting = group.sessions.filter { !$0.isPinned && (attention[$0.id] ?? SessionAttention.none) == SessionAttention.none }
            return resting.isEmpty ? nil : ProjectGroup(id: group.id, name: group.name, sessions: resting)
        }
    }

    /// Every session, top to bottom.
    var order: [SessionInfo] {
        waiting + running + pinned + folders.flatMap(\.sessions)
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
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.visible)
        .accessibilityLabel(Text(app.host?.name ?? "Mac"))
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
