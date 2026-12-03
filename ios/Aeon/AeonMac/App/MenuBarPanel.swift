import AeonCore
import SwiftUI

/// The Mac app in the menu bar: whether the Mac answers, what waits for a decision with Allow and
/// Deny, what works, and the app itself. Aeon's own menu (the daemon, phones) stays the menu bar
/// app's.
struct MenuBarPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    /// Decisions answered from here: their row says so for a moment.
    @State private var answered: [DecisionKey: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(app.connection == .connected ? Color.success : Color.inkFaint)
                    .frame(width: 8, height: 8)
                Text(app.host?.name ?? "Mac")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            if app.decisions.isEmpty {
                Text("No session is waiting for a decision")
                    .font(.system(size: 12))
                    .foregroundStyle(.inkSecondary)
            } else {
                section("Needs You")
                ForEach(oldestBySession, id: \.decision.id) { decision, count in
                    DecisionRow(decision: decision, count: count, session: app.sessions.first { $0.id == decision.sessionId },
                                answered: answered[decision.id]) { allow in
                        answered[decision.id] = allow
                        guard let remote = app.remote else { return }
                        Task { try? await remote.reply(allow ? .allow : .deny(message: nil), to: decision) }
                    } open: {
                        open(decision.sessionId, title: decision.title ?? "")
                    }
                }
            }
            let working = app.sessions.filter { app.attention(for: $0) == .running }
            if !working.isEmpty {
                section("In Progress")
                ForEach(working) { session in
                    Button {
                        open(session.id, title: session.displayTitle)
                    } label: {
                        WorkingRow(session: session, activity: app.activity(for: session))
                    }
                    .buttonStyle(.plain)
                }
            }
            Divider()
            menuButton("Open Aeon", keys: "⌘O") { MacApp.openMainWindow?(); NSApp.activate() }
            menuButton("New Session", keys: "⌘N") {
                MacApp.openMainWindow?()
                NSApp.activate()
            }
            menuButton("Settings…", keys: "⌘,") {
                NSApp.activate()
                openSettings()
            }
            Divider()
            menuButton("Quit Aeon", keys: "⌘Q") { NSApp.terminate(nil) }
        }
        .font(.system(size: 13))
        .padding(14)
        .frame(width: 340)
        // An answered row folds into its word, and goes once the Mac says it no longer waits.
        .animation(.smooth(duration: 0.3), value: answered)
        .animation(.smooth(duration: 0.3), value: app.decisions)
        .onAppear {
            MacApp.openMainWindow = { openWindow(id: "main") }
        }
    }

    /// A row for each session that waits: its oldest decision, and how many wait there. Answering
    /// it brings up the next.
    private var oldestBySession: [(decision: WaitingDecision, count: Int)] {
        var counts: [String: Int] = [:]
        var oldest: [WaitingDecision] = []
        for decision in app.decisions {
            if counts[decision.sessionId] == nil { oldest.append(decision) }
            counts[decision.sessionId, default: 0] += 1
        }
        return oldest.map { ($0, counts[$0.sessionId] ?? 1) }
    }

    private func section(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.inkSecondary)
    }

    private func menuButton(_ title: LocalizedStringKey, keys: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: keys)
                    .foregroundStyle(.inkSecondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func open(_ sessionId: String, title: String) {
        guard let hostId = app.currentHostId else { return }
        MacApp.open(SessionRoute(hostId: hostId, sessionId: sessionId, title: title))
    }
}

/// A decision in the menu: the session and whose it is, what the agent wants, and Open, Deny,
/// Allow; a question or a plan opens its session.
private struct DecisionRow: View {
    @Environment(AppModel.self) private var app
    let decision: WaitingDecision
    /// How many wait in its session, this one first.
    let count: Int
    let session: SessionInfo?
    let answered: Bool?
    let answer: (Bool) -> Void
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(.waiting)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(decision.title ?? session?.displayTitle ?? decision.request.tool.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                signature
            }
            if let what = decision.request.tool.subject?.line {
                Text(verbatim: what)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
            }
            if let answered {
                (answered ? Text("Allowed") : Text("Denied"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(answered ? Color.successInk : Color.dangerInk)
            } else {
                HStack(spacing: 6) {
                    Button("Open", action: open)
                    Spacer()
                    if isPlain {
                        Button("Deny") { answer(false) }
                        Button("Allow") { answer(true) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(.surface, in: .rect(cornerRadius: 10))
    }

    private var isPlain: Bool {
        decision.request.ask.kind == .permission && decision.request.ask.allows && decision.request.ask.denies
    }

    /// `▪ Claude Code · cc-remote`, or `· 1 of 3` where more wait in the session: only the square
    /// in the agent's color.
    private var signature: some View {
        let agent = decision.agent ?? session?.agent
        let product = AgentCatalog.shared.product(agent, hostId: app.currentHostId)
        let rest = count > 1 ? String(localized: "\(1) of \(count)") : session?.folderName
        return HStack(spacing: 5) {
            AgentSwatch(agent: agent)
            Text(verbatim: rest.map { "\(product) · \($0)" } ?? product)
                .font(.system(size: 12))
                .foregroundStyle(.inkSecondary)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

/// A session at work in the menu: its title, and whose it is with what it does and how long.
private struct WorkingRow: View {
    @Environment(AppModel.self) private var app
    let session: SessionInfo
    let activity: SessionActivity

    var body: some View {
        HStack(spacing: 8) {
            WorkingDot()
            Text(session.displayTitle)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            AgentSwatch(agent: session.agent)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(verbatim: doing(at: context.date))
                    .font(.system(size: 12))
                    .foregroundStyle(.inkSecondary)
                    .monospacedDigit()
            }
            .fixedSize()
        }
        .frame(minHeight: 28)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(AgentCatalog.shared.product(session.agent, hostId: app.currentHostId)), \(session.displayTitle), \(doing(at: .now))"))
    }

    /// `Command · 2:14`, `Running · 0:41`.
    private func doing(at now: Date) -> String {
        let tool = activity.tool ?? String(localized: "Running")
        guard let since = activity.since else { return tool }
        let seconds = max(0, now.timeIntervalSince(since))
        let time = Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
        return "\(tool) · \(time)"
    }
}
