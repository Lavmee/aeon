import AeonChat
import SwiftUI

/// The session as a chat: transcript, tool cards, permission prompts and the composer.
struct SessionChatView: View {
    @Bindable var model: SessionModel
    let title: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openSessionPanel) private var openPanel
    @State private var scheme = ChatScheme()
    /// The chat has followed the session before: coming back to the front, it is not opened anew.
    @State private var hasFollowed = false

    var body: some View {
        // Read the array here so any change, in place or appended, updates the chat. What Claude
        // does now comes last, as an answer's "typing" row: what arrives takes its place.
        let messages = model.messages
        let status = model.liveStatus.map { ChatMessage.custom(id: LiveStatus.id, .incoming, $0) }
        ChatView(messageCount: messages.count + (status == nil ? 0 : 1), message: { messages.indices.contains($0) ? messages[$0] : status! }) {
            SessionComposer(model: model)
        }
        // The session opening anew: the chat starts over. Earlier messages go above without it.
        .id(model.historyGeneration)
        .chatStyle(.assistant)
        .chatAccentColor(.accent)
        .chatAppearance(.remote)
        .chatCustomMessage { message in
            FollowsScheme(scheme: scheme) {
                if let user = message.custom?.value(as: UserMessage.self) {
                    UserMessageView(id: message.id, message: user)
                } else if let group = message.custom?.value(as: StepGroup.self) {
                    StepGroupView(id: message.id, group: group)
                } else if let summary = message.custom?.value(as: TurnSummary.self) {
                    TurnSummaryView(summary: summary)
                } else if let notice = message.custom?.value(as: Notice.self) {
                    NoticeView(notice: notice)
                } else if let row = message.custom?.value(as: EarlierMessages.self) {
                    EarlierMessagesView(row: row)
                } else if let status = message.custom?.value(as: LiveStatus.self) {
                    LiveStatusView(status: status)
                }
            }
        }
        .onChange(of: colorScheme, initial: true) {
            scheme.value = colorScheme
        }
        .chatEmptyState(
            title: model.isLoaded ? String(localized: "Nothing here yet") : String(localized: "Loading…"),
            message: model.isLoaded ? String(localized: "Tell Claude what to do in this session.") : nil
        )
        .environment(model)
        // The model and effort, out of the composer's chip, over the whole chat.
        .overlay {
            if let anchor = model.runSettingsAnchor {
                let models = ModelCatalog.shared.models(hostId: model.hostId)
                if model.macSettings != nil {
                    // The session on the Mac: the phone's own over its menu's.
                    RunSettingsCard(choice: Binding(get: { model.macChoice }, set: { model.macChoice = $0 }), models: models,
                                    note: String(localized: "From the next request, over the menu on \(model.hostWord)"),
                                    anchor: anchor, baseline: model.macBaseline(in: models), isMacSession: true) {
                        model.runSettingsAnchor = nil
                    }
                } else {
                    RunSettingsCard(choice: $model.choice, models: models, note: String(localized: "For the next run"), anchor: anchor) {
                        model.runSettingsAnchor = nil
                    }
                }
            }
        }
        // The title is a menu, as the desktop app's; under it the folder and branch.
        .navigationTitle(title)
        .navigationSubtitle(SessionMenu.place(of: model) ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleMenu {
            SessionMenu(model: model)
        }
        .toolbar {
            // On the right, the session's panel, which has the changes too; where there is no
            // panel, the changes themselves.
            if let openPanel {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Session Panel", systemImage: "sidebar.right") { openPanel() }
                }
            } else if model.diffTotal.added + model.diffTotal.removed > 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.showsChanges = true
                    } label: {
                        DiffLabel.text(model.diffTotal)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 4)
                    }
                    .accessibilityLabel("Changes: lines added \(model.diffTotal.added), removed \(model.diffTotal.removed)")
                }
            }
        }
        .navigationDestination(isPresented: $model.showsChanges) {
            ChangesView(model: model)
        }
        .safeAreaInset(edge: .top) {
            if let error = model.runError {
                ErrorBanner(message: error) {
                    model.runError = nil
                }
            }
        }
        .sensoryFeedback(.warning, trigger: model.unansweredPrompts) { old, new in new > old }
        .onChange(of: model.unansweredPrompts) { old, new in
            if new > old, let request = model.pendingPrompt {
                AccessibilityNotification.Announcement(String(localized: "Claude wants: \(ToolSummary.displayName(tool: request.toolName))")).post()
            }
        }
        .sheet(item: $model.selectedTool) { detail in
            StepSheet(detail: detail)
                .environment(model)
        }
        .fullScreenCover(item: $model.shownPicture) { key in
            PictureViewer(key: key, host: model.pictureHost)
        }
        .sheet(item: $model.shownPlan) { plan in
            PlanSheet(plan: plan)
        }
        .sheet(item: $model.editingMessage) { editing in
            WaitingMessageEditor(editing: editing) { model.saveEdit(editing, text: $0) }
        }
        // Followed while the app is in front: in the background the Mac asks its own questions,
        // and the phone's radio rests.
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            let opening = !hasFollowed
            hasFollowed = true
            await model.follow(opening: opening)
        }
    }
}

/// The chat's title menu: how the steps show, the changes, and for a session open on the Mac,
/// leaving its questions to it.
private struct SessionMenu: View {
    @Bindable var model: SessionModel
    @Environment(\.openSessionPanel) private var openPanel

    var body: some View {
        Toggle(isOn: Binding(get: { !model.isDetailed }, set: { if $0 { model.setDetailed(false) } })) {
            Label("Compact View", systemImage: "list.bullet")
            Text("Steps folded into rows")
        }
        Toggle(isOn: Binding(get: { model.isDetailed }, set: { if $0 { model.setDetailed(true) } })) {
            Label("Detailed View", systemImage: "list.bullet.indent")
            Text("Every step open")
        }
        Divider()
        if let openPanel {
            Button("Session Panel", systemImage: "sidebar.right") { openPanel() }
        }
        if model.diffTotal.added + model.diffTotal.removed > 0 {
            Button("Changes", systemImage: "plus.forwardslash.minus") { model.showsChanges = true }
        }
        if model.desktop != nil {
            Divider()
            Toggle(isOn: $model.decidesOnMac) {
                Label("Always Decide on \(model.hostWord)", systemImage: "desktopcomputer")
                Text("Claude's questions will stay on \(model.hostWord)")
            }
        }
    }

    /// `aeon · fix/ci`; without the Mac and nothing kept, that instead. With what was kept,
    /// the banner over the field tells of the Mac.
    static func place(of model: SessionModel) -> String? {
        if model.streamError != nil, !model.isLoaded {
            return String(localized: "can't reach \(model.hostWord)")
        }
        let folder = model.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        let branch = model.gitBranch.flatMap { $0.isEmpty || $0 == "HEAD" ? nil : $0 }
        let parts = [folder, branch].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The light or dark the screen is in, for the views the chat hosts in its cells. The SDK hands them
/// the chat's environment as it was when it filled the cell, so a card on screen as the phone turns
/// dark would keep light colors on a dark page.
@Observable
@MainActor
final class ChatScheme {
    var value: ColorScheme = .light
}

/// A view in a cell of the chat, in the light or dark the screen is in now.
private struct FollowsScheme<Content: View>: View {
    let scheme: ChatScheme
    @ViewBuilder let content: Content

    var body: some View {
        content.environment(\.colorScheme, scheme.value)
    }
}
