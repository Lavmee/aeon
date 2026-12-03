import AeonChat
import AeonCore
import SwiftUI

/// A new session: which agent, where it works, the folders recent sessions were in to pick from,
/// and the composer with how the agent runs. The first message starts it, and the session then
/// takes the screen.
struct NewSessionScreen: View {
    let initialFolder: String?
    let onStarted: (SessionRoute) -> Void
    @Environment(AppModel.self) private var model
    /// In an object: the chat hosts the folder list apart, and redraws it from what it reads.
    @State private var choice = FolderChoice()
    private var folder: String? {
        get { choice.folder }
        nonmutating set { choice.folder = newValue }
    }
    /// The agent picked here; none for the Mac's first.
    @State private var pickedAgent: String?
    /// The mode picked here; until one is, the one last picked that the agent has.
    @State private var pickedMode: String?
    @State private var runChoice = RunChoice.lastPicked
    /// The composer's chip in the window while the card with the model and effort is open over it.
    @State private var runSettingsAnchor: CGRect?
    /// The first message while Claude starts with it, and after, if it didn't.
    @State private var first: ChatMessage?
    @State private var errorMessage: String?
    @State private var isTypingFolder = false
    @State private var typedFolder = ""
    /// The message Claude starts with, files named: sent again by the bubble's retry.
    @State private var prompt = ""

    private var isStarting: Bool {
        if case .sending? = first?.status { true } else { false }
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
                                agent: agent, agentName: agentName, mode: mode, choice: runChoice, card: $runSettingsAnchor,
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
                RunSettingsCard(choice: $runChoice, models: models, note: String(localized: "For this session"),
                                anchor: anchor, isMacSession: hostedAgent != nil, isHostedAgent: hostedAgent != nil) {
                    runSettingsAnchor = nil
                }
            }
        }
        .chatAppearance(.remote)
        .chatEmptyState {
            FolderList(choice: choice, folders: model.recentFolders, branches: model.recentBranches, macName: model.host?.name,
                       agentName: agentName, isHosted: hostedAgent != nil,
                       agents: AgentCatalog.shared.agents(hostId: model.currentHostId), agent: agentPick) {
                typedFolder = folder ?? ""
                isTypingFolder = true
            }
        }
        .navigationTitle("New Session")
        .inlineNavigationTitle()
        .safeAreaInset(edge: .top) {
            if let errorMessage {
                ErrorBanner(message: errorMessage) {
                    self.errorMessage = nil
                }
            }
        }
        .alert("Folder on \(model.host?.word ?? "Mac")", isPresented: $isTypingFolder) {
            TextField("/Users/…", text: $typedFolder)
                .typedAsIs()
            Button("Cancel", role: .cancel) {}
            Button("Choose") {
                let path = typedFolder.trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { choice.pick(path) }
            }
        } message: {
            Text("The full path of the folder to start \(agentName) in.")
        }
        .onAppear {
            if let initialFolder, folder == nil { choice.pick(initialFolder) }
            folder = folder ?? model.recentFolders.first
            // The agent whose sessions the list shows.
            if pickedAgent == nil, let shown = model.shownAgent { agentPick.wrappedValue = shown }
        }
        // The folders come with the list of sessions, which may come after this screen, kept from
        // before and then the Mac's: until one is picked, the newest session's folder.
        .onChange(of: model.recentFolders.first) { _, recent in
            if !choice.isPicked { folder = recent }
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

    /// Another agent starts with its own default model and mode: what was picked for the last one
    /// may not be its.
    private var agentPick: Binding<String?> {
        let first = AgentCatalog.shared.agent(nil, hostId: model.currentHostId)?.id
        return Binding(get: { pickedAgent ?? first }, set: { picked in
            guard picked != (pickedAgent ?? first) else { return }
            pickedAgent = picked
            pickedMode = nil
            runChoice = picked == nil || picked == first ? .lastPicked : .standard
        })
    }

    private var mode: Binding<String?> {
        Binding(get: { pickedMode ?? AgentMode.lastPicked(in: agent) }, set: { pickedMode = $0 })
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
    let agentName: String
    @Binding var mode: String?
    let choice: RunChoice
    @Binding var card: CGRect?
    let models: [ModelOption]
    /// The agent's runs take thinking on or off for a model without effort.
    let switchesThinking: Bool
    let start: (String) -> Void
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
            RunSettingsButtons(agent: agent, mode: $mode, choice: choice, models: models, card: $card,
                               note: String(localized: "For this session"), switchesThinking: switchesThinking)
        }
    }

    private var canStart: Bool {
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.paths.isEmpty
        return folderName != nil && hasContent && !attachments.isUploading
    }
}

/// The folder a new session starts in.
@Observable
@MainActor
final class FolderChoice {
    var folder: String?
    /// Picked or given, rather than the newest session's: it stays as the list comes in.
    private(set) var isPicked = false

    func pick(_ path: String) {
        folder = path
        isPicked = true
    }
}

/// Which agent works, where the Mac has more than one, and where: the folders recent sessions were
/// in with their branches, the chosen one ticked, and another folder, typed or from further back.
private struct FolderList: View {
    let choice: FolderChoice
    let folders: [String]
    let branches: [String: String]
    let macName: String?
    let agentName: String
    /// The agent has a host of its own, whose window shows the session.
    let isHosted: Bool
    let agents: [AgentInfo]
    @Binding var agent: String?
    let typeFolder: () -> Void

    /// As many as fit over the composer; the rest are under "Other Folder…".
    private static let shown = 5

    var body: some View {
        let listed = Self.listed(folders, chosen: choice.folder)
        let rest = folders.filter { !listed.contains($0) }
        VStack(alignment: .leading, spacing: 14) {
            if agents.count > 1 {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Who Should Work?")
                        .font(.title2.bold())
                        .foregroundStyle(.ink)
                        .padding(.horizontal, 4)
                        .accessibilityAddTraits(.isHeader)
                    AgentPicker(agents: agents, selection: $agent)
                }
                .padding(.bottom, 6)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Where Should \(agentName) Work?")
                    .font(.title2.bold())
                    .foregroundStyle(.ink)
                    .accessibilityAddTraits(.isHeader)
                (isHosted
                    ? Text("\(agentName) will start in this folder on \(macName ?? "Mac"), and the session will show in its window.")
                    : Text("\(agentName) will start in this folder on \(macName ?? "Mac")."))
                    .font(.subheadline)
                    .foregroundStyle(.inkSecondary)
            }
            .padding(.horizontal, 4)
            VStack(spacing: 0) {
                ForEach(listed, id: \.self) { path in
                    Button {
                        choice.pick(path)
                    } label: {
                        row(path, isChosen: choice.folder == path)
                    }
                    .buttonStyle(.plain)
                    Divider()
                        .padding(.leading, 64)
                }
                Group {
                    if rest.isEmpty {
                        Button(action: typeFolder) { otherLabel }
                    } else {
                        Menu {
                            ForEach(rest, id: \.self) { path in
                                Button {
                                    choice.pick(path)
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
                    }
                }
                .buttonStyle(.plain)
            }
            .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 560)
    }

    private func row(_ path: String, isChosen: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.inkSecondary)
                .frame(width: 36, height: 36)
                .background(.chatPage, in: .rect(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                Text(verbatim: [PathFormatting.short(path), branches[path]].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isChosen {
                Image(systemName: "checkmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.accent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 64)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private var otherLabel: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 36, height: 36)
            Text("Other Folder…")
                .font(.body)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.accent)
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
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
}
