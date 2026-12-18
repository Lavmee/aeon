import AeonCore
import SwiftUI

/// Claude's question in place of the field: what it wants to do, with what, and the answers in
/// reach of a thumb. "Deny and Explain" turns the card into a note for Claude where it
/// stands, without a new screen. A session open on the Mac can leave the question to it.
struct DecisionCard: View {
    @Environment(SessionModel.self) private var model
    let request: PermissionRequest
    let cwd: String?
    /// `2 of 3`, while several wait.
    var counter: (index: Int, total: Int)?
    @State private var isExplaining = false
    @State private var note = ""
    @FocusState private var isNoteFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isExplaining {
                explanation
            } else {
                question
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 28, style: .continuous))
        .sensoryFeedback(.selection, trigger: isExplaining)
    }

    private var summary: String {
        ToolSummary.text(request.tool, cwd: cwd)
    }

    private var traits: ToolTraits { ToolTraits(request.tool) }

    // MARK: The question

    @ViewBuilder
    private var question: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: traits.step.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.waiting)
                .frame(width: 32, height: 32)
                .background(.waitingSoft, in: .rect(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(ToolSummary.question(traits))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let counter {
                        Text("\(counter.index) of \(counter.total)")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.ink)
                            .monospacedDigit()
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(.fillMuted, in: .capsule)
                            .contentTransition(.numericText())
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)

        if model.agent == "codex" {
            // A single approval can cover several files or a network grant. The call
            // beneath it can be absent or show only one file, so show the full request.
            ScrollView {
                Text(verbatim: codexDetails)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 140)
            .background(.chatPage, in: .rect(cornerRadius: 14, style: .continuous))
        } else if let content = blockContent {
            Button {
                if let toolUseId = request.toolUseId {
                    model.showDetails(for: toolUseId)
                }
            } label: {
                HStack(spacing: 10) {
                    content
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if request.toolUseId != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.inkFaint)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.chatPage, in: .rect(cornerRadius: 14, style: .continuous))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Details")
            .accessibilityValue(summary)
        }

        #if os(macOS)
        if beside {
            BesideNote(agent: model.agent, product: model.agentProduct, hostWord: model.hostWord)
        }
        #endif

        HStack(spacing: 10) {
            if request.ask.denies {
                Button {
                    model.answer(request, SessionModel.denial(of: request))
                } label: {
                    Text("Deny")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.ink)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(.surfaceRaised, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .macShortcut(.delete, modifiers: .command)
                .contextMenu {
                    if request.ask.deniesWithNote {
                        Button("Deny and Explain", systemImage: "text.bubble") { explain() }
                    }
                }
            }
            if request.ask.allows {
                Button {
                    model.answer(request, .allow)
                } label: {
                    Text("Allow")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(.accentFill, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .macShortcut(.return)
            }
        }

        #if os(iOS)
        if beside {
            BesideNote(agent: model.agent, product: model.agentProduct, hostWord: model.hostWord)
        }
        #endif

        HStack(spacing: 0) {
            if model.canPassToMac, model.isFromMac(request) {
                // The session is open on the Mac: the person there can take this one.
                DecisionLink(title: model.decideElsewhere) { model.passToMac(request) }
            } else if request.ask.deniesWithNote {
                link("Deny and Explain") { explain() }
                    .macShortcut(.escape)
            }
            if allowsAllEdits {
                // As Claude Code's own "Yes, allow all edits": the session goes on accepting them.
                link("Allow All Edits") { model.answer(request, .allowAlways(scope: "edits")) }
            }
            if allowsAuto {
                // The way up for a session the Mac took in asking: its menu there only goes down
                // from a phone.
                link("Allow and Use Auto") { model.answer(request, .allowAlways(scope: "auto")) }
            }
            #if os(macOS)
            if model.plainPrompts.count > 1 {
                // Several agents asking at once, as the design's stack has them: ⌥↩ lets them all run.
                link("Allow All") { model.allowAll() }
                    .macShortcut(.return, modifiers: .option)
            }
            #endif
        }
    }

    /// The agent's own window shows the request too.
    private var beside: Bool {
        model.decidesBeside && model.isFromMac(request)
    }

    /// An edit asked about in a session that asks before each: the answer can stop the asking.
    private var allowsAllEdits: Bool {
        request.ask.allowsAlways("edits") && modeKind == .ask
    }

    /// A call asked about in a session below the agent's Auto: the answer can put it there. An
    /// edit that can stop the asking offers that instead, and the next call this.
    private var allowsAuto: Bool {
        request.ask.allowsAlways("auto") && !allowsAllEdits && (modeKind == .ask || modeKind == .acceptEdits)
            && model.offersMode(.auto)
    }

    /// What the mode of the session the request waits in is.
    private var modeKind: AgentMode.Kind? {
        model.modeKind(model.isFromMac(request) ? model.macMode : model.mode)
    }

    /// Under the question: the agent asking, and what it is about where the block doesn't say it.
    private var subtitle: String? {
        guard let agent = model.agent(of: request) else { return about }
        return [String(localized: "Agent “\(agent)”"), about].compactMap { $0 }.joined(separator: " · ")
    }

    private var about: String? {
        let tool = request.tool
        switch tool.kind {
        case .edit(_?), .write:
            let diff = DiffStat(tool)
            return [summary, diff.map { "+\($0.added) −\($0.removed)" }].compactMap { $0 }.joined(separator: " · ")
        case .fetch:
            return tool.args["url"]?.string.flatMap { URL(string: $0)?.host() }
        default:
            let description = request.description ?? ToolSummary.description(of: tool)
            return description == summary ? nil : description
        }
    }

    /// What the request is: the command, or the lines an edit changes.
    private var codexDetails: String {
        let tool = request.tool
        var lines = [String]()
        if let dir = tool.args["cwd"]?.string { lines.append(dir) }
        if let root = tool.args["grantRoot"]?.string { lines.append("grantRoot = " + root) }
        for file in tool.args["changes"]?.array ?? [] {
            if let path = file.object?["path"]?.string { lines.append(path) }
            if let diff = file.object?["diff"]?.string { lines.append(diff) }
        }
        if tool.args["changes"] == nil { lines.append(summary) }
        return lines.joined(separator: "\n")
    }

    private var blockContent: AnyView? {
        if let hunks = FileEdit.hunks(of: request.tool) {
            let lines = hunks.flatMap(\.lines).filter { $0.kind != .kept }
            guard !lines.isEmpty else { return nil }
            return AnyView(VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.prefix(3).enumerated()), id: \.offset) { _, line in
                    Text((line.kind == .added ? "+ " : "− ") + line.text)
                        .foregroundStyle(line.kind == .added ? Color.successInk : Color.dangerInk)
                        .lineLimit(1)
                }
                if lines.count > 3 {
                    Text("…\(lines.count - 3) more lines")
                        .foregroundStyle(.inkSecondary)
                }
            }
            .font(.system(size: 13, design: .monospaced)))
        }
        guard !summary.isEmpty else { return nil }
        let text = if case .command(let command, _, _) = request.tool.kind { command } else { summary }
        return AnyView(Text(text)
            .font(.system(size: 14, design: .monospaced))
            .foregroundStyle(.ink)
            .lineLimit(3)
            .multilineTextAlignment(.leading))
    }

    // MARK: Deny with a note

    @ViewBuilder
    private var explanation: some View {
        HStack(spacing: 12) {
            Text(ToolSummary.denial(traits))
                .font(.body.weight(.semibold))
                .foregroundStyle(.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Cancel") {
                withAnimation(.smooth(duration: 0.35)) { isExplaining = false }
            }
            .macShortcut(.escape)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.accent)
            .frame(minHeight: 32)
        }
        if !summary.isEmpty {
            Text(summary)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.top, -6)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("What should \(model.agentName) do instead?")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.inkSecondary)
            TextField("For example: run only the tests first", text: $note, axis: .vertical)
                .font(.body)
                .lineLimit(3, reservesSpace: true)
                .focused($isNoteFocused)
                .tint(.accent)
                .padding(12)
                .background(.chatPage, in: .rect(cornerRadius: 16, style: .continuous))
        }
        HStack(spacing: 12) {
            Text("\(model.agentName) gets the denial along with this note")
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.answer(request, SessionModel.denial(of: request, note: note))
            } label: {
                Text("Deny")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
    }

    private func explain() {
        withAnimation(.smooth(duration: 0.35)) { isExplaining = true }
        isNoteFocused = true
    }

    private func link(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .modifier(DecisionLinkStyle())
    }
}

/// A quieter answer under a decision's buttons, as a link.
struct DecisionLink: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .modifier(DecisionLinkStyle())
    }
}

private struct DecisionLinkStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(.accent)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(.rect)
    }
}

/// Under a decision of an agent that shows it in its own window too: the first answer counts.
struct BesideNote: View {
    let agent: String?
    let product: String
    let hostWord: String

    var body: some View {
        let style = AgentStyle(agent)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "display")
                .font(.system(size: Self.iconSize))
                .accessibilityHidden(true)
            text
                .font(Self.font)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(style.ink)
        .padding(.vertical, Self.vertical)
        .padding(.horizontal, Self.horizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.soft, in: .rect(cornerRadius: Self.radius, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    #if os(macOS)
    // On the Mac the agent's window is a glance away, and the other card closes by itself.
    private var text: Text {
        Text("This request is also open in the \(product) window. The first answer counts, and the other card closes.")
    }
    private static let font = Font.system(size: 12, weight: .medium)
    private static let iconSize: CGFloat = 14
    private static let vertical: CGFloat = 8
    private static let horizontal: CGFloat = 10
    private static let radius: CGFloat = 9
    #else
    private var text: Text {
        Text("This request is also open in the \(product) window on \(hostWord). The first answer counts.")
    }
    private static let font = Font.footnote.weight(.medium)
    private static let iconSize: CGFloat = 16
    private static let vertical: CGFloat = 9
    private static let horizontal: CGFloat = 12
    private static let radius: CGFloat = 14
    #endif
}
