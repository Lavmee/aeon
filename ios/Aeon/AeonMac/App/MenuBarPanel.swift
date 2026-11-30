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
                ForEach(app.decisions) { decision in
                    DecisionRow(decision: decision, answered: answered[decision.id]) { allow in
                        answered[decision.id] = allow
                        guard let remote = app.remote else { return }
                        Task { try? await remote.decide(decision, allow: allow) }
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
                        HStack(spacing: 8) {
                            WorkingDot()
                            Text(session.displayTitle)
                                .lineLimit(1)
                            Spacer()
                        }
                        .contentShape(.rect)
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

/// A decision in the menu: the session, what Claude wants, and Open, Deny, Allow; a question or a
/// plan opens its session.
private struct DecisionRow: View {
    let decision: WaitingDecision
    let answered: Bool?
    let answer: (Bool) -> Void
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(decision.title ?? ToolSummary.displayName(tool: decision.request.toolName))
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
            if let what = decision.request.input["command"]?.string ?? decision.request.input["file_path"]?.string {
                Text(verbatim: what)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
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
        decision.request.toolName != "AskUserQuestion" && decision.request.toolName != "ExitPlanMode"
    }
}
