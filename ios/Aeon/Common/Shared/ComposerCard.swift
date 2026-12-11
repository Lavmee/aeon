import AeonCore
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
    /// Fast mode is on: ↯ at the end of the field, as Claude Code has it by its prompt.
    var isFast = false
    @ViewBuilder let leading: Leading
    @FocusState private var isFocused: Bool
    /// Where the card is in the window, for one over the chat to stand above it.
    @State private var frame = WindowFrame()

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
            HStack(alignment: .top, spacing: 8) {
                TextField(placeholder, text: $text, axis: .vertical)
                    .textStyle(.bodyLarge)
                    .lineLimit(1...8)
                    .focused($isFocused)
                    .tint(.accent)
                    #if os(macOS)
                    .textFieldStyle(.plain)
                    // On the Mac ↩ sends, as in the desktop app; ⇧↩ or ⌥↩ starts a new line.
                    .onKeyPress(.return, phases: .down) { press in
                        if !press.modifiers.isDisjoint(with: [.shift, .option]) {
                            text += "\n"
                        } else if case .send(true) = action {
                            onSend()
                        }
                        return .handled
                    }
                    #endif
                if isFast {
                    // As tall as the field's first line, beside it: the card keeps its height.
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.accent)
                        .frame(height: 22)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                        .accessibilityLabel("Fast Mode")
                }
            }
            .animation(.spring(duration: 0.4, bounce: 0.4), value: isFast)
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
        .background(WindowFrameProbe(frame: frame))
        .environment(\.composerFrame, frame)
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
        .accessibilityLabel(action == .stop ? Text("Stop") : Text("Send"))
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

/// A menu in the composer's lower row, by its choice's name: `Ask ⌄`, `Model ⌄`.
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
            // A model's name beside the mode's fills the row: `Accept Edits` and `Opus 4.8` fit a
            // little smaller rather than cut.
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.inkSecondary)
        .padding(.horizontal, 6)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}

/// The permission mode as the composer's menu, and the chip with the model and how hard it works,
/// which opens the card over the chat (`RunSettingsCard`), as in the desktop app.
struct RunSettingsButtons: View {
    /// Whose modes the menu offers; none until the Mac has listed them, and then no menu.
    let agent: AgentInfo?
    @Binding var mode: String?
    let choice: RunChoice
    let models: [ModelOption]
    /// While the card is open over the chip: the chip's place across, from the composer's top
    /// edge down, in the window.
    @Binding var card: CGRect?
    /// Under the modes: when they apply.
    var note = String(localized: "For the next run")
    /// A model without effort thinks or not by a switch, which an agent with a host of its own
    /// doesn't have.
    var switchesThinking = true
    @State private var chip = WindowFrame()
    @Environment(\.composerFrame) private var composer

    var body: some View {
        if let agent, !agent.offeredModes.isEmpty {
            let title = mode.map(agent.modeName) ?? ""
            Menu {
                PermissionModePicker(agent: agent, mode: $mode)
                Text(note)
            } label: {
                ComposerMenuLabel(title: title)
            }
            .menuOrder(.fixed)
            .composerMenu()
            .accessibilityLabel("Permission Mode: \(title)")
        }
        Button {
            // The card grows out of the chip and stands above the whole composer, whatever is
            // written in it: the chip's place across, the composer's top edge down.
            guard let chip = chip.current else { return }
            let top = composer?.current?.minY ?? chip.minY
            card = CGRect(x: chip.minX, y: top, width: chip.width, height: chip.maxY - top)
        } label: {
            ModelChipLabel(title: ModelChoice.shortTitle(choice.model, in: models),
                           rank: choice.level(in: models).flatMap(Effort.rank),
                           thinks: switchesThinking && choice.thinking, isOpen: card != nil)
        }
        .buttonStyle(.plain)
        .background(WindowFrameProbe(frame: chip))
        .accessibilityLabel("Model: \(ModelChoice.shortTitle(choice.model, in: models))")
        .accessibilityValue(chipValue)
        .accessibilityHint("Model, effort, and fast mode")
    }

    private var chipValue: String {
        var parts: [String] = []
        if let level = choice.level(in: models) {
            parts.append(String(localized: "effort: \(Effort.title(level).lowercased())"))
        } else if switchesThinking {
            parts.append(choice.thinking ? String(localized: "thinking on") : String(localized: "thinking off"))
        }
        if choice.isFast(in: models) { parts.append(String(localized: "fast mode")) }
        return parts.joined(separator: ", ")
    }
}

/// For a session open in Claude on the Mac: the mode it runs in, which goes only lower from here,
/// and its model and effort, which the phone puts over the Mac's menu for its requests.
struct MacSettingsButtons: View {
    let model: SessionModel
    let settings: DesktopSettings
    let models: [ModelOption]
    @State private var chip = WindowFrame()
    @Environment(\.composerFrame) private var composer

    var body: some View {
        if let mode = model.macMode, let agent = model.agentInfo {
            let title = agent.modeName(mode)
            Menu {
                ForEach(agent.offeredModes) { option in
                    let isOn = mode == option.id
                    let moves = settings.setsMode && agent.canMoveOpen(from: mode, to: option.id)
                    Toggle(isOn: Binding(get: { isOn }, set: { if $0 { model.setMacMode(option.id) } })) {
                        Text(agent.name(of: option))
                        if isOn || moves {
                            if let meaning = agent.meaning(of: option) { Text(meaning) }
                        } else {
                            Text("Only on \(model.hostWord)")
                        }
                    }
                    .disabled(!isOn && !moves)
                }
                if !settings.setsMode {
                    Text("Change the mode on \(model.hostWord)")
                } else if !agent.raisesOpen {
                    Text("Lower it here, raise it on \(model.hostWord)")
                }
            } label: {
                ComposerMenuLabel(title: title)
            }
            .menuOrder(.fixed)
            .composerMenu()
            .accessibilityLabel("Permission Mode on \(model.hostWord): \(title)")
        }
        let choice = model.macChoice
        let title = ModelChoice.shortTitle(choice.model, in: models)
        Button {
            guard let chip = chip.current else { return }
            let top = composer?.current?.minY ?? chip.minY
            model.runSettingsAnchor = CGRect(x: chip.minX, y: top, width: chip.width, height: chip.maxY - top)
        } label: {
            ModelChipLabel(title: title, rank: choice.level(in: models).flatMap(Effort.rank), thinks: false,
                           isOpen: model.runSettingsAnchor != nil, fromPhone: settings.isOverridden)
        }
        .buttonStyle(.plain)
        .background(WindowFrameProbe(frame: chip))
        .accessibilityLabel("Model: \(title)")
        .accessibilityValue(choice.level(in: models).map { String(localized: "effort: \(Effort.title($0).lowercased())") } ?? "")
        .accessibilityHint(settings.isOverridden ? Text("Picked on the phone, over the menu on \(model.hostWord)") : Text("Model & Effort"))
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

extension View {
    /// A chip of the composer that opens a menu: its label draws its own chevron, which the Mac
    /// would draw a second time, and its button's bezel.
    func composerMenu() -> some View {
        #if os(macOS)
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        #else
        self
        #endif
    }
}
