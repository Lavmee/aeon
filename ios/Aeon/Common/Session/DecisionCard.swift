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
        ToolSummary.text(tool: request.toolName, input: request.input, cwd: cwd)
    }

    // MARK: The question

    @ViewBuilder
    private var question: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: ToolSummary.symbol(tool: request.toolName))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.waiting)
                .frame(width: 32, height: 32)
                .background(.waitingSoft, in: .rect(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(ToolSummary.question(tool: request.toolName))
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

        if let content = blockContent {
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

        HStack(spacing: 10) {
            Button {
                model.answer(request, allow: false)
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
                Button("Deny and Explain", systemImage: "text.bubble") { explain() }
            }
            Button {
                model.answer(request, allow: true)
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

        HStack(spacing: 0) {
            if model.isFromMac(request) {
                // The session is open on the Mac: the person there can take this one.
                link("Decide on \(model.hostWord)") { model.passToMac(request) }
            } else {
                link("Deny and Explain") { explain() }
                    .macShortcut(.escape)
            }
            if allowsAllEdits {
                // As Claude Code's own "Yes, allow all edits": the session goes on accepting them.
                link("Allow All Edits") { model.answer(request, allow: true, mode: .acceptEdits) }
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

    /// An edit asked about in a session that asks before each: the answer can stop the asking.
    private var allowsAllEdits: Bool {
        ["Edit", "MultiEdit", "Write", "NotebookEdit"].contains(request.toolName)
            && (model.isFromMac(request) ? model.macMode == "default" : model.mode == .standard)
    }

    /// Under the question: the agent asking, and what it is about where the block doesn't say it.
    private var subtitle: String? {
        guard let agent = model.agent(of: request) else { return about }
        return [String(localized: "Agent “\(agent)”"), about].compactMap { $0 }.joined(separator: " · ")
    }

    private var about: String? {
        let input = request.input
        switch request.toolName {
        case "Edit", "MultiEdit", "Write":
            let diff = DiffStat(tool: request.toolName, input: input)
            return [summary, diff.map { "+\($0.added) −\($0.removed)" }].compactMap { $0 }.joined(separator: " · ")
        case "WebFetch":
            return input["url"]?.string.flatMap { URL(string: $0)?.host() }
        default:
            let description = request.description ?? input["description"]?.string
            return description == summary ? nil : description
        }
    }

    /// What the request is: the command, or the lines an edit changes.
    private var blockContent: AnyView? {
        if let hunks = FileEdit.hunks(tool: request.toolName, input: request.input) {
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
        let text = request.toolName == "Bash" ? request.input["command"]?.string ?? summary : summary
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
            Text(ToolSummary.denial(tool: request.toolName))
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
            Text("What should Claude do instead?")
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
            Text("Claude gets the denial along with this note")
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.answer(request, allow: false, note: note)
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
