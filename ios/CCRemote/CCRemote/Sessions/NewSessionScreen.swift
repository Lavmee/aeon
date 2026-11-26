import CCRemoteCore
import ForeskoChatSDK
import SwiftUI

/// A new session: where Claude works, the folders recent sessions were in to pick from, and the
/// composer with how Claude runs. The first message starts it, and the session then takes the
/// screen.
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
    @State private var mode = PermissionMode.standard
    @State private var claudeModel = ClaudeModel.standard
    @State private var thinking = SessionModel.thinksByDefault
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
                        Text("Claude запускается на Mac…")
                            .textStyle(.footnote, weight: .medium)
                            .foregroundStyle(.inkSecondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 24)
                    .frame(minHeight: 28)
                }
                NewSessionField(folderName: folder.map { URL(fileURLWithPath: $0).lastPathComponent }, isStarting: isStarting,
                                commands: model.currentHostId.map { CommandCatalog.shared.commands(hostId: $0, cwd: folder) } ?? [],
                                mode: $mode, claudeModel: $claudeModel, thinking: $thinking, start: start)
            }
            .composerBackdrop()
        }
        .onRetrySending { _ in start(prompt) }
        .chatAppearance(.remote)
        .chatEmptyState {
            FolderList(choice: choice, folders: model.recentFolders, macName: model.host?.name) {
                typedFolder = folder ?? ""
                isTypingFolder = true
            }
        }
        .navigationTitle("Новая сессия")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            if let errorMessage {
                ErrorBanner(message: errorMessage) {
                    self.errorMessage = nil
                }
            }
        }
        .alert("Папка на Mac", isPresented: $isTypingFolder) {
            TextField("/Users/…", text: $typedFolder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Отмена", role: .cancel) {}
            Button("Выбрать") {
                let path = typedFolder.trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { folder = path }
            }
        } message: {
            Text("Полный путь к папке, в которой запустить Claude.")
        }
        .onAppear {
            folder = folder ?? initialFolder ?? model.recentFolders.first
        }
        // The folders come with the list of sessions, which may come after this screen.
        .onChange(of: model.recentFolders.first) { _, recent in
            if folder == nil { folder = recent }
        }
        // The folder's own commands, for the composer's menu.
        .task(id: folder) {
            guard let folder, let hostId = model.currentHostId, let host = model.remote else { return }
            await CommandCatalog.shared.refresh(hostId: hostId, cwd: folder, host: host)
        }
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
                let route = try await model.startSession(in: folder, prompt: prompt, mode: mode, claudeModel: claudeModel, thinking: thinking)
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
    @Binding var mode: PermissionMode
    @Binding var claudeModel: ClaudeModel
    @Binding var thinking: Bool
    let start: (String) -> Void
    @State private var text = ""
    @State private var attachments = ComposerAttachments()

    var body: some View {
        ComposerCard(
            placeholder: folderName.map { "Что сделать в \($0)?" } ?? "Что сделать?",
            text: $text,
            action: isStarting ? .busy : .send(enabled: canStart),
            onSend: {
                start(AttachedFiles.message(text, paths: attachments.paths))
                text = ""
                attachments.clear()
            },
            attachments: attachments,
            commands: commands
        ) {
            AttachButton(attachments: attachments)
            RunSettingsButtons(mode: $mode, claudeModel: $claudeModel, thinking: $thinking, note: "Для этой сессии")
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
}

/// Where Claude works: the folders recent sessions were in, the chosen one ticked, and another
/// folder, typed or from further back.
private struct FolderList: View {
    let choice: FolderChoice
    let folders: [String]
    let macName: String?
    let typeFolder: () -> Void

    /// As many as fit over the composer; the rest are under "Другая папка…".
    private static let shown = 5

    var body: some View {
        let listed = Self.listed(folders, chosen: choice.folder)
        let rest = folders.filter { !listed.contains($0) }
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Где работаем?")
                    .font(.title2.bold())
                    .foregroundStyle(.ink)
                Text("Claude запустится в этой папке на \(macName ?? "Mac").")
                    .font(.subheadline)
                    .foregroundStyle(.inkSecondary)
            }
            .padding(.horizontal, 4)
            VStack(spacing: 0) {
                ForEach(listed, id: \.self) { path in
                    Button {
                        choice.folder = path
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
                                    choice.folder = path
                                } label: {
                                    Text(URL(fileURLWithPath: path).lastPathComponent)
                                    Text(verbatim: PathFormatting.short(path))
                                }
                            }
                            Divider()
                            Button("Ввести путь…", systemImage: "keyboard", action: typeFolder)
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
                Text(verbatim: PathFormatting.short(path))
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
            Text("Другая папка…")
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
