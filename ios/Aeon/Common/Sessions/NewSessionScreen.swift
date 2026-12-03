import AeonChat
import AeonCore
import SwiftUI

/// A new session: the agent, picked in the computer's chip as for the list of sessions (on the Mac,
/// in the sidebar's), where it works, from the folders its recent sessions were in (DeepSeek
/// Harness's workspaces), and the composer with how the agent runs. Each agent's places are a page
/// of their own, sliding as the agent changes. The first message starts the session, which then
/// takes the screen.
struct NewSessionScreen: View {
    let initialFolder: String?
    let onStarted: (SessionRoute) -> Void
    @Environment(AppModel.self) private var model
    /// In an object: the chat hosts the folder list apart, and redraws it from what it reads.
    @State private var choice = FolderChoice()
    /// The mode picked here for each agent, by its id ("" on a Mac of one agent); until one is, the
    /// one last picked that the agent has.
    @State private var pickedModes: [String: String] = [:]
    /// The model and effort picked here for each agent, as its modes.
    @State private var runChoices: [String: RunChoice] = [:]
    /// The composer's chip in the window while the card with the model and effort is open over it.
    @State private var runSettingsAnchor: CGRect?
    /// The first message while Claude starts with it, and after, if it didn't.
    @State private var first: ChatMessage?
    @State private var errorMessage: String?
    @State private var isTypingFolder = false
    @State private var typedFolder = ""
    /// The message Claude starts with, files named: sent again by the bubble's retry.
    @State private var prompt = ""

    #if os(macOS)
    private static let pageGap: CGFloat = 28
    #else
    private static let pageGap: CGFloat = 24
    #endif

    private var isStarting: Bool {
        if case .sending? = first?.status { true } else { false }
    }

    /// The agent the session is of: the one whose sessions the list shows; none on a Mac of one.
    private var pickedAgent: String? { model.shownAgent }

    /// Where the session starts: the place picked on the agent's page, else its newest session's.
    private var folder: String? {
        choice.folder(of: pickedAgent) ?? model.recentFolders(of: pickedAgent).first
    }

    var body: some View {
        let messages = first.map { [$0] } ?? []
        ChatView(messageCount: messages.count, message: { messages[$0] }) {
            VStack(spacing: 4) {
                if isStarting {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("\(agentName) is starting on \(model.host?.word ?? "Mac")…")
                            .textStyle(.footnote, weight: .medium)
                            .foregroundStyle(.inkSecondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 24)
                    .frame(minHeight: 28)
                }
                NewSessionField(folderName: folder.map { URL(fileURLWithPath: $0).lastPathComponent }, isStarting: isStarting,
                                commands: model.currentHostId.map { CommandCatalog.shared.commands(hostId: $0, cwd: folder, agent: hostedAgent) } ?? [],
                                agent: agent, agents: model.listedAgents, agentName: agentName, mode: mode, choice: runChoice,
                                card: $runSettingsAnchor,
                                models: models, switchesThinking: hostedAgent == nil, start: start)
            }
            .composerBackdrop()
        }
        .onRetrySending { _ in start(prompt) }
        // The model and effort, out of the composer's chip, over the whole screen.
        .overlay {
            if let anchor = runSettingsAnchor {
                // An agent with a host of its own keeps its sessions' model and effort itself, with
                // no fast mode or thinking switch, and nothing is kept here for later.
                RunSettingsCard(choice: runChoiceBinding, models: models, note: String(localized: "For this session"),
                                anchor: anchor, isMacSession: hostedAgent != nil, isHostedAgent: hostedAgent != nil) {
                    runSettingsAnchor = nil
                }
            }
        }
        .chatAppearance(.remote)
        .chatEmptyState {
            VStack(spacing: 16) {
                #if os(iOS)
                // The same chip as the drawer's: the agent picked here is the list's too.
                ComputerChip()
                #endif
                AgentPager(agents: model.listedAgents, shown: pickedAgent, gap: Self.pageGap) { agent in
                    PlaceList(agent: agent, choice: choice, folders: model.recentFolders(of: agent),
                              branches: model.recentBranches(of: agent), chosen: choice.folder(of: agent) ?? model.recentFolders(of: agent).first,
                              inWorkspaces: AgentCatalog.shared.agent(agent, hostId: model.currentHostId)?.workspaces == true,
                              macName: model.host?.name ?? "Mac") {
                        typedFolder = folder ?? ""
                        isTypingFolder = true
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .padding(.top, 8)
        }
        .navigationTitle("New Session")
        .inlineNavigationTitle()
        #if os(macOS)
        // As a session's window: the title, and under it whose session it will be and where.
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                WindowTitle(title: String(localized: "New Session"), agent: pickedAgent, hostId: model.currentHostId,
                            place: model.host?.name ?? "Mac", hasMenu: false)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        #endif
        .safeAreaInset(edge: .top) {
            if let errorMessage {
                ErrorBanner(message: errorMessage) {
                    self.errorMessage = nil
                }
            }
        }
        .alert(inWorkspaces ? "Workspace on \(model.host?.word ?? "Mac")" : "Folder on \(model.host?.word ?? "Mac")",
               isPresented: $isTypingFolder) {
            TextField("/Users/…", text: $typedFolder)
                .typedAsIs()
            Button("Cancel", role: .cancel) {}
            Button("Choose") {
                let path = typedFolder.trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { choice.pick(path, for: pickedAgent) }
            }
        } message: {
            inWorkspaces
                ? Text("The full path of the workspace to start \(agentName) in.")
                : Text("The full path of the folder to start \(agentName) in.")
        }
        .onAppear {
            if let initialFolder, choice.folder(of: pickedAgent) == nil { choice.pick(initialFolder, for: pickedAgent) }
        }
        // The Mac's agents, and the agent's models, for the composer's menus.
        .task(id: model.currentHostId) {
            guard let hostId = model.currentHostId, let host = model.remote else { return }
            await AgentCatalog.shared.refresh(hostId: hostId, host: host)
        }
        .task(id: [model.currentHostId, hostedAgent]) {
            guard let hostId = model.currentHostId, let host = model.remote else { return }
            await ModelCatalog.shared.refresh(hostId: hostId, agent: hostedAgent, host: host)
        }
        // The folder's own commands, for the composer's menu.
        .task(id: [folder, hostedAgent]) {
            guard let folder, let hostId = model.currentHostId, let host = model.remote else { return }
            await CommandCatalog.shared.refresh(hostId: hostId, cwd: folder, agent: hostedAgent, host: host)
        }
    }

    /// The agent the new session is of: the one picked, else the Mac's first.
    private var agent: AgentInfo? {
        AgentCatalog.shared.agent(pickedAgent, hostId: model.currentHostId)
    }

    private var agentName: String {
        AgentCatalog.shared.name(pickedAgent, hostId: model.currentHostId)
    }

    /// The picked agent where it has a host of its own: not the Mac's first, which the daemon runs
    /// itself.
    private var hostedAgent: String? {
        guard let pickedAgent, pickedAgent != AgentCatalog.shared.agent(nil, hostId: model.currentHostId)?.id else { return nil }
        return pickedAgent
    }

    private var models: [ModelOption] {
        ModelCatalog.shared.models(hostId: model.currentHostId, agent: hostedAgent)
    }

    /// The agent's sessions run in its workspaces, which the screen names so.
    private var inWorkspaces: Bool { agent?.workspaces == true }

    // Each agent has its own mode and model: another agent's default may not be the last one's.
    // The bindings hold the agent they were made for, so the composer's chips of the agent leaving
    // keep its values as they go.

    private var mode: Binding<String?> {
        let agent = agent
        let key = pickedAgent ?? ""
        return Binding(get: { pickedModes[key] ?? AgentMode.lastPicked(in: agent) }, set: { pickedModes[key] = $0 })
    }

    private var runChoice: RunChoice { runChoiceBinding.wrappedValue }

    private var runChoiceBinding: Binding<RunChoice> {
        let key = pickedAgent ?? ""
        let standard: RunChoice = hostedAgent == nil ? .lastPicked : .standard
        return Binding(get: { runChoices[key] ?? standard }, set: { runChoices[key] = $0 })
    }

    private func start(_ message: String) {
        guard let folder, !isStarting else { return }
        let prompt = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        self.prompt = prompt
        errorMessage = nil
        // The bubble names the files rather than their paths on the Mac.
        let (text, paths) = AttachedFiles.split(prompt)
        let shown = ([text] + paths.map { "📎 " + URL(fileURLWithPath: $0).lastPathComponent }).filter { !$0.isEmpty }.joined(separator: "\n")
        first = ChatMessage(id: first?.id ?? UUID().uuidString, .outgoing, shown, date: .now, status: .sending(progress: 0))
        Task {
            do {
                let route = if let hostedAgent {
                    try await model.startSession(of: hostedAgent, in: folder, prompt: prompt, mode: mode.wrappedValue, choice: runChoice)
                } else {
                    try await model.startSession(in: folder, prompt: prompt, mode: mode.wrappedValue, choice: runChoice)
                }
                onStarted(route)
            } catch {
                first?.status = .failed
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// The new session's card, with what is being written kept here: a keystroke redraws the card,
/// not the screen and its chat.
private struct NewSessionField: View {
    let folderName: String?
    let isStarting: Bool
    /// What a session in the folder can run as `/name`.
    let commands: [SlashCommand]
    let agent: AgentInfo?
    /// The Mac's agents in their chips' order, for the side another agent's chips come from.
    let agents: [String?]
    let agentName: String
    @Binding var mode: String?
    let choice: RunChoice
    @Binding var card: CGRect?
    let models: [ModelOption]
    /// The agent's runs take thinking on or off for a model without effort.
    let switchesThinking: Bool
    let start: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text = ""
    @State private var attachments = ComposerAttachments()

    var body: some View {
        ComposerCard(
            placeholder: folderName.map { String(localized: "What should \(agentName) do in \($0)?") } ?? String(localized: "What should \(agentName) do?"),
            text: $text,
            action: isStarting ? .busy : .send(enabled: canStart),
            onSend: {
                start(AttachedFiles.message(text, paths: attachments.paths))
                text = ""
                attachments.clear()
            },
            attachments: attachments,
            commands: commands,
            isFast: choice.isFast(in: models)
        ) {
            AttachButton(attachments: attachments)
            // Another agent's mode and model come in from the side its chip is on.
            HStack(spacing: 0) {
                RunSettingsButtons(agent: agent, mode: $mode, choice: choice, models: models, card: $card,
                                   note: String(localized: "For this session"), switchesThinking: switchesThinking)
            }
            .id(agent?.id)
            .transition(AgentSide.transition(AgentSide.of(agent?.id, in: agents)))
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3), value: agent?.id)
    }

    private var canStart: Bool {
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.paths.isEmpty
        return folderName != nil && hasContent && !attachments.isUploading
    }
}

/// The place each agent's new session starts in, as picked on its page: each agent has its own.
@Observable
@MainActor
final class FolderChoice {
    /// By the agent's id; "" for a Mac of one agent.
    private var picks: [String: String] = [:]

    /// The place picked for the agent; none until one is, when its newest session's is taken.
    func folder(of agent: String?) -> String? {
        picks[agent ?? ""]
    }

    func pick(_ path: String, for agent: String?) {
        picks[agent ?? ""] = path
    }
}

/// An agent's page of places: the folders its recent sessions were in with their branches (DeepSeek
/// Harness's workspaces), the chosen one ticked in the agent's color, and another, typed or from
/// further back.
private struct PlaceList: View {
    let agent: String?
    let choice: FolderChoice
    let folders: [String]
    let branches: [String: String]
    let chosen: String?
    /// The agent's sessions run in its workspaces, which the page names so.
    let inWorkspaces: Bool
    let macName: String
    let typeFolder: () -> Void

    /// As many as fit over the composer; the rest are under "Other Folder…".
    private static let shown = 5

    var body: some View {
        let listed = Self.listed(folders, chosen: chosen)
        let rest = folders.filter { !listed.contains($0) }
        VStack(alignment: .leading, spacing: Metrics.headerGap) {
            (inWorkspaces ? Text("Workspace") : Text("Folder"))
                .font(Metrics.header)
                .foregroundStyle(.inkSecondary)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(listed, id: \.self) { path in
                    Button {
                        choice.pick(path, for: agent)
                    } label: {
                        row(path, isChosen: chosen == path)
                    }
                    .buttonStyle(PlaceRowStyle())
                }
                Group {
                    if rest.isEmpty {
                        Button(action: typeFolder) { otherLabel }
                    } else {
                        Menu {
                            ForEach(rest, id: \.self) { path in
                                Button {
                                    choice.pick(path, for: agent)
                                } label: {
                                    Text(URL(fileURLWithPath: path).lastPathComponent)
                                    Text(verbatim: PathFormatting.short(path))
                                }
                            }
                            Divider()
                            Button("Enter a Path…", systemImage: "keyboard", action: typeFolder)
                        } label: {
                            otherLabel
                        }
                        #if os(macOS)
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        #endif
                    }
                }
                .buttonStyle(PlaceRowStyle())
            }
            .background(.surface, in: .rect(cornerRadius: Metrics.radius, style: .continuous))
            .clipShape(.rect(cornerRadius: Metrics.radius, style: .continuous))
        }
        .padding(.horizontal, Metrics.inset)
        .frame(maxWidth: Metrics.width)
        .frame(maxWidth: .infinity)
    }

    /// A place: its tile, name and path with the branch, a line under it.
    private func row(_ path: String, isChosen: Bool) -> some View {
        let style = AgentStyle(agent)
        return HStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: Metrics.icon, weight: .medium))
                .foregroundStyle(isChosen ? style.ink : Color.inkSecondary)
                .frame(width: Metrics.tile, height: Metrics.tile)
                .background(isChosen ? style.soft : Metrics.tileFill, in: .rect(cornerRadius: Metrics.tileRadius, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(Metrics.name)
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                Text(verbatim: [PathFormatting.short(path), branches[path]].compactMap { $0 }.joined(separator: " · "))
                    .font(Metrics.detail)
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "checkmark")
                .font(.system(size: Metrics.icon, weight: .bold))
                .foregroundStyle(style.ink)
                .opacity(isChosen ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 14)
        .frame(minHeight: Metrics.rowHeight)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.line)
                .frame(height: 0.5)
        }
        .contentShape(.rect)
        .animation(.easeInOut(duration: 0.2), value: isChosen)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private var otherLabel: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus")
                .font(.system(size: Metrics.icon, weight: .semibold))
                .frame(width: Metrics.tile, height: Metrics.tile)
            Group {
                #if os(macOS)
                inWorkspaces ? Text("Other Workspace on \(macName)…") : Text("Other Folder on \(macName)…")
                #else
                inWorkspaces ? Text("Other Workspace…") : Text("Other Folder…")
                #endif
            }
            .font(Metrics.other)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.accent)
        .padding(.horizontal, 14)
        .frame(minHeight: Metrics.otherHeight)
        .contentShape(.rect)
    }

    /// The first recent folders, and the chosen one if it isn't among them: typed, or from further back.
    private static func listed(_ folders: [String], chosen: String?) -> [String] {
        var listed = Array(folders.prefix(shown))
        if let chosen, !listed.contains(chosen) {
            listed.insert(chosen, at: 0)
            if listed.count > shown { listed.removeLast() }
        }
        return listed
    }

    /// The design's measures: the iPhone's in its type sizes, the Mac's denser.
    private enum Metrics {
        #if os(macOS)
        static let header = Font.system(size: 12, weight: .semibold)
        static let headerGap: CGFloat = 12
        static let name = Font.system(size: 13, weight: .semibold)
        static let detail = Font.system(size: 12)
        static let other = Font.system(size: 13, weight: .medium)
        static let icon: CGFloat = 14
        static let tile: CGFloat = 30
        static let tileRadius: CGFloat = 8
        static let tileFill = Color.macWindow
        static let rowHeight: CGFloat = 52
        static let otherHeight: CGFloat = 44
        static let radius: CGFloat = 14
        static let inset: CGFloat = 28
        static let width: CGFloat = MacMetrics.column
        #else
        static let header = Font.subheadline.weight(.semibold)
        static let headerGap: CGFloat = 8
        static let name = Font.body.weight(.medium)
        static let detail = Font.footnote
        static let other = Font.body
        static let icon: CGFloat = 15
        static let tile: CGFloat = 34
        static let tileRadius: CGFloat = 10
        static let tileFill = Color.chatPage
        static let rowHeight: CGFloat = 58
        static let otherHeight: CGFloat = 52
        static let radius: CGFloat = 22
        static let inset: CGFloat = 16
        static let width: CGFloat = 560
        #endif
    }
}

/// A place's row: on the Mac, lit under the pointer.
private struct PlaceRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Lit(isPressed: configuration.isPressed) { configuration.label }
    }

    private struct Lit<Label: View>: View {
        let isPressed: Bool
        @ViewBuilder let label: Label
        @State private var isHovered = false

        var body: some View {
            label
                .background(isPressed ? Color.fillMuted : isHovered ? Self.hover : .clear)
                #if os(macOS)
                .onHover { isHovered = $0 }
                #endif
        }

        #if os(macOS)
        private static var hover: Color { .macHover }
        #else
        private static var hover: Color { .clear }
        #endif
    }
}
