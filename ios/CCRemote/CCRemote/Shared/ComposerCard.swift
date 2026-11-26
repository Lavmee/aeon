import CCRemoteCore
import SwiftUI

/// What the round button at the end of the composer does now.
enum ComposerAction: Equatable {
    /// Sends what is written; off while there is nothing to send, or it can't go yet.
    case send(enabled: Bool)
    /// Stops what Claude is doing.
    case stop
    /// Something is on its way, a session starting: nothing to tap.
    case busy
}

/// The composer: a gray card with the files to go, the field, and under it the plus and what the
/// run starts with on the left and the round button on the right; over it, while a slash
/// command's name is written, the session's commands. Opaque, not glass: SwiftUI's glass over the
/// history has the chat scroll at about 45 frames a second instead of 120 (ForeskoChatSDK's README).
struct ComposerCard<Leading: View>: View {
    let placeholder: String
    @Binding var text: String
    let action: ComposerAction
    let onSend: () -> Void
    var onStop: () -> Void = {}
    /// The files of the next message, over the field.
    var attachments: ComposerAttachments?
    /// What the session can run as `/name`, for the menu over the card.
    var commands: [SlashCommand] = []
    @ViewBuilder let leading: Leading
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            if isFocused, let query = SlashQuery.name(in: text) {
                let matches = SlashQuery.matches(query, in: commands)
                if !matches.isEmpty {
                    SlashCommandMenu(commands: matches, query: query) { command in
                        // Its arguments follow; the menu goes once the space is there.
                        text = "/\(command.name) "
                    }
                }
            }
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let attachments, !attachments.isEmpty {
                AttachmentStrip(attachments: attachments)
            }
            TextField(placeholder, text: $text, axis: .vertical)
                .textStyle(.bodyLarge)
                .lineLimit(1...8)
                .focused($isFocused)
                .tint(.accent)
                .padding(.horizontal, 6)
                .padding(.top, 6)
            HStack(spacing: 2) {
                leading
                Spacer(minLength: 8)
                button
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .background(.surface, in: .rect(cornerRadius: 26, style: .continuous))
        // A tap anywhere on the card writes; its buttons keep their own taps.
        .contentShape(.rect)
        .onTapGesture { isFocused = true }
        .padding(.horizontal, ComposerMetrics.inset)
        // Off the keyboard's edge, and the home indicator's.
        .padding(.bottom, 8)
    }

    private var button: some View {
        Button {
            switch action {
            case .send: onSend()
            case .stop: onStop()
            case .busy: break
            }
        } label: {
            ZStack {
                Circle().fill(fill)
                if action == .busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: action == .stop ? "stop.fill" : "arrow.up")
                        .font(.system(size: action == .stop ? 13 : 16, weight: .bold))
                        .foregroundStyle(action == .stop ? Color.chatPage : isEnabled ? Color.white : Color.inkFaint)
                }
            }
            .frame(width: 34, height: 34)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(action == .stop ? "Остановить" : "Отправить")
        .sensoryFeedback(.impact(weight: .light), trigger: action == .stop)
    }

    private var isEnabled: Bool {
        switch action {
        case .send(let enabled): enabled
        case .stop: true
        case .busy: false
        }
    }

    private var fill: Color {
        switch action {
        case .send(true): .accentFill
        case .send(false): .surfaceRaised
        case .stop: .ink
        case .busy: .accentFill
        }
    }
}

/// The composer's measures, shared by what stands over it: the status line, the decision card.
enum ComposerMetrics {
    /// From the chat's own margin of 14: 26 from the screen's edges.
    static let inset: CGFloat = 12
}

/// An icon button in the composer's lower row: the plus.
struct ComposerTool: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(.inkSecondary)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
    }
}

/// A menu in the composer's lower row, by its choice's name: `Спрашивать ⌄`, `Модель ⌄`.
struct ComposerMenuLabel: View {
    let title: String
    /// A blue bulb before the title: Claude thinks before it answers.
    var thinks = false

    var body: some View {
        HStack(spacing: 4) {
            if thinks {
                Image(systemName: "lightbulb")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.accent)
            }
            Text(title)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.inkSecondary)
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}

/// The permission mode, model and thinking a run of Claude starts with, as the composer's menus,
/// as in the desktop app.
struct RunSettingsButtons: View {
    @Binding var mode: PermissionMode
    @Binding var claudeModel: ClaudeModel
    @Binding var thinking: Bool
    /// Under the choices: when they apply.
    var note = "Для следующего запуска"

    var body: some View {
        Menu {
            PermissionModePicker(mode: $mode)
            Text(note)
        } label: {
            ComposerMenuLabel(title: mode.title)
        }
        .accessibilityLabel("Режим разрешений: \(mode.title)")
        Menu {
            Section("Модель") {
                ForEach(ClaudeModel.allCases, id: \.self) { option in
                    Toggle(option.pickerTitle, isOn: Binding(get: { claudeModel == option }, set: { if $0 { claudeModel = option } }))
                }
            }
            Section {
                Toggle(isOn: $thinking) {
                    Text("Размышления")
                    Text("Думает перед ответом")
                    Image(systemName: "lightbulb")
                }
            }
            Text(note)
        } label: {
            ComposerMenuLabel(title: claudeModel.shortTitle, thinks: thinking)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Модель: \(claudeModel.title)")
        .accessibilityValue(thinking ? "Размышления включены" : "")
    }
}

extension View {
    /// Under the composer's rows, the chat's page, coming out of the history over 24 points. The
    /// SDK's own fade is still light where the rows over the card are, and the history would show
    /// through their words. A gradient, not glass: it costs the scroll nothing.
    func composerBackdrop() -> some View {
        background {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.chatPage.opacity(0), .chatPage], startPoint: .top, endPoint: .bottom)
                    .frame(height: 24)
                Color.chatPage
            }
            .padding(.top, -24)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}
