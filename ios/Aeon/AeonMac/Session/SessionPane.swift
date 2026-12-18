import AeonCore
import SwiftUI

/// A session in the window: its history, the composer under it with Claude's questions, and the
/// session's panel on the right. The window follows the session while it is open; it watches it
/// (takes Claude's decisions from its window on the Mac) only while it is in front.
struct SessionPane: View {
    let route: SessionRoute
    @Binding var showsInspector: Bool
    /// A line to show, as a search found it.
    var focusLine: Binding<UInt64?> = .constant(nil)
    @Environment(AppModel.self) private var app

    var body: some View {
        if let model = app.sessionModel(for: route) {
            let listed = route.hostId == app.currentHostId ? app.sessions.first { $0.id == route.sessionId } : nil
            SessionContent(model: model, title: listed?.displayTitle ?? route.title, showsInspector: $showsInspector,
                           focusLine: focusLine)
                .id(route)
                // Outside the session's identity: the panel stays as another session opens and only
                // what is in it changes, instead of being laid out anew from nothing each time.
                .modifier(SessionInspector(model: model, showsInspector: $showsInspector))
        } else {
            ContentUnavailableView("\(app.hosts.first { $0.id == route.hostId }?.word ?? "Mac") isn't connected",
                                   systemImage: "laptopcomputer.slash")
        }
    }
}

private struct SessionContent: View {
    @Bindable var model: SessionModel
    @Environment(AppModel.self) private var app
    let title: String
    @Binding var showsInspector: Bool
    @Binding var focusLine: UInt64?
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        MacTranscript(model: model, focusLine: $focusLine)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SessionComposer(model: model)
                    .frame(maxWidth: MacMetrics.column + 2 * ComposerMetrics.inset)
                    .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let error = model.runError {
                    ErrorBanner(message: error) { model.runError = nil }
                        .frame(maxWidth: MacMetrics.column)
                }
            }
            // The model and effort, out of the composer's chip, over the whole pane.
            .overlay {
                if let anchor = model.runSettingsAnchor {
                    RunSettings(model: model, anchor: anchor)
                }
            }
            .environment(model)
            .background(.macWindow)
            // The window's own title stays for the Window menu and Mission Control; the toolbar
            // draws one of its own, with the agent's tag, which a window's subtitle can't.
            .navigationTitle(title)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Menu {
                        SessionTitleMenu(model: model, showsInspector: $showsInspector)
                    } label: {
                        WindowTitle(title: title, agent: model.agent, hostId: model.hostId, place: SessionPlace.of(model))
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItemGroup(placement: .primaryAction) {
                    if model.diffTotal.added + model.diffTotal.removed > 0 {
                        Button {
                            withAnimation(.smooth(duration: 0.35)) { model.showsChanges = true }
                        } label: {
                            DiffLabel.text(model.diffTotal)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .help("Changes")
                        .accessibilityLabel("Changes: lines added \(model.diffTotal.added), removed \(model.diffTotal.removed)")
                    }
                    Button("Session Panel", systemImage: "sidebar.right") {
                        withAnimation(.smooth(duration: 0.35)) { showsInspector.toggle() }
                    }
                }
            }
            .sheet(item: $model.selectedTool) { detail in
                StepSheet(detail: detail)
                    .environment(model)
                    .frame(minWidth: 560, minHeight: 420)
            }
            .pictureViewer($model.shownPicture, among: model.shownAmong, host: model.pictureHost)
            .sheet(item: $model.shownPlan) { plan in
                PlanSheet(plan: plan)
                    .frame(minWidth: 560, minHeight: 480)
            }
            .sheet(item: $model.editingMessage) { editing in
                WaitingMessageEditor(editing: editing) { model.saveEdit(editing, text: $0) }
            }
            .onChange(of: appearsActive, initial: true) { _, active in
                model.watches = active
            }
            // What the Mac's run here asks while another device follows it.
            .onChange(of: app.decisions, initial: true) { _, waiting in
                model.adopt(waiting)
            }
            .task(id: model.sessionId) {
                await model.follow(opening: true)
            }
            .focusedSceneValue(\.sessionModel, model)
    }
}

/// The session's panel on the right; the changes slide in in its place.
private struct SessionInspector: ViewModifier {
    @Bindable var model: SessionModel
    @Binding var showsInspector: Bool

    func body(content: Content) -> some View {
        content
            .inspector(isPresented: Binding(get: { showsInspector || model.showsChanges },
                                            set: { if !$0 { showsInspector = false; model.showsChanges = false } })) {
                Group {
                    if model.showsChanges {
                        NavigationStack {
                            ChangesView(model: model)
                                .toolbar {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("Done") { withAnimation(.smooth(duration: 0.35)) { model.showsChanges = false } }
                                    }
                                }
                        }
                    } else {
                        SessionPanel(model: model, isShown: showsInspector) { model.showsChanges = true }
                    }
                }
                // Each session's own panel, in the same column.
                .id(model.sessionId)
                .environment(model)
                .inspectorColumnWidth(min: 260, ideal: model.showsChanges ? 520 : MacMetrics.inspector, max: 760)
            }
    }
}

/// The model and effort card, as the composer's chip opens it.
private struct RunSettings: View {
    @Bindable var model: SessionModel
    let anchor: CGRect

    var body: some View {
        let models = model.models
        if model.macSettings != nil {
            // The session open on the Mac: this app's choice over its menu's.
            RunSettingsCard(choice: Binding(get: { model.macChoice }, set: { model.macChoice = $0 }), models: models,
                            note: model.isHostedAgent ? String(localized: "For this session")
                                : String(localized: "From the next request, over the menu on \(model.hostWord)"),
                            anchor: anchor, baseline: model.macBaseline(in: models), isMacSession: true,
                            isHostedAgent: model.isHostedAgent) {
                model.runSettingsAnchor = nil
            }
        } else {
            RunSettingsCard(choice: $model.choice, models: models, note: String(localized: "For the next run"), anchor: anchor) {
                model.runSettingsAnchor = nil
            }
        }
    }
}

/// The title's menu: how the steps show, the panel and the changes, another window, and for a
/// session open on the Mac, leaving its questions to it.
struct SessionTitleMenu: View {
    @Bindable var model: SessionModel
    @Binding var showsInspector: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Toggle(isOn: Binding(get: { !model.isDetailed }, set: { if $0 { model.setDetailed(false) } })) {
            Text("Compact View")
        }
        Toggle(isOn: Binding(get: { model.isDetailed }, set: { if $0 { model.setDetailed(true) } })) {
            Text("Detailed View")
        }
        Divider()
        Toggle("Session Panel", isOn: $showsInspector)
        if model.diffTotal.added + model.diffTotal.removed > 0 {
            Button("Changes") { model.showsChanges = true }
        }
        Button("Open in New Window") {
            openWindow(value: SessionRoute(hostId: model.hostId, sessionId: model.sessionId, title: ""))
        }
        if model.canPassToMac, model.desktop != nil {
            Divider()
            Toggle(isOn: $model.decidesOnMac) {
                model.decidesBeside ? Text("Always Decide in \(model.agentProduct)") : Text("Always Decide on \(model.hostWord)")
            }
        }
        if !model.codexQueueOnly, model.phase != .idle || model.desktop?.busy == true {
            Divider()
            Button("Stop") { model.interrupt() }
        }
    }
}

/// `MacBook Pro · aeon · fix/ci`, under the title; without the Mac and nothing kept, that instead.
@MainActor
enum SessionPlace {
    static func of(_ model: SessionModel) -> String {
        if model.streamError != nil, !model.isLoaded {
            return String(localized: "can't reach \(model.hostWord)")
        }
        return [model.hostName, model.folderAndBranch].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A window's title in its toolbar: the session's, with a chevron for its menu, or a new one's; under
/// it whose it is and where: the agent's tag, the computer, the folder, the branch.
struct WindowTitle: View {
    let title: String
    let agent: String?
    let hostId: String?
    let place: String
    /// A menu opens from it: a session's, not a new one's.
    var hasMenu = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                if hasMenu {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.inkSecondary)
                }
            }
            HStack(spacing: 5) {
                // A new session's agent, picked in the sidebar, comes in from its chip's side.
                AgentTag(agent: agent, name: AgentCatalog.shared.product(agent, hostId: hostId), size: .title)
                    .id(agent)
                    .transition(AgentSide.transition(AgentSide.of(agent, in: AgentCatalog.shared.agents(hostId: hostId).map(\.id))))
                Text(verbatim: place)
                    .font(.system(size: 11))
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3), value: agent)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 8)
        .contentShape(.rect)
    }
}
