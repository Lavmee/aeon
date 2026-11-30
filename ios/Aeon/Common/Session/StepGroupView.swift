import AeonCore
import SwiftUI

/// Claude's steps between two things it said, as the desktop app shows them: one quiet line that
/// says what they did, `Made a plan, ran a command ›`, open on a tap; under it the step in
/// progress, with what it runs.
struct StepGroupView: View {
    @Environment(SessionModel.self) private var model
    let id: String
    let group: StepGroup

    var body: some View {
        if let call = group.lone {
            switch call.tool {
            case "ExitPlanMode":
                PlanCard(call: call, plan: model.transcript.toolInputs[call.toolUseId]?["plan"]?.string ?? "")
            default:
                QuestionAnswersView(call: call)
            }
        } else {
            steps
        }
    }

    /// The steps' line, open on a tap, Claude's thoughts among them; a thought with no step after
    /// it is a line of its own.
    @ViewBuilder
    private var steps: some View {
        if let thought = group.loneThought {
            ThoughtRow(messageID: id, thought: thought)
        } else {
            let finished = group.finished
            VStack(alignment: .leading, spacing: 6) {
                if !finished.isEmpty || group.thoughtWithWords != nil {
                    summaryRow(finished)
                    if group.isExpanded {
                        StepList(group: group)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                if let current = group.current {
                    CurrentStep(call: current)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func summaryRow(_ calls: [ToolCall]) -> some View {
        let weightiest = calls.map { ToolSummary.kind(of: $0.tool) }.max()
        return Button {
            withAnimation(.smooth(duration: 0.3)) { model.toggleSteps(messageID: id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: weightiest?.symbol ?? "lightbulb")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                summary(calls)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.inkFaint)
                    .rotationEffect(.degrees(group.isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .font(.subheadline)
            .foregroundStyle(.inkSecondary)
            .frame(minHeight: 32)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(group.isExpanded ? "expanded" : "collapsed")
    }

    /// The line, with the lines its edits changed, and what went wrong. Claude's thoughts are in
    /// the group, not in its line, as the desktop app has it.
    private func summary(_ calls: [ToolCall]) -> Text {
        // Only thought so far, the step after it under way: how long it thought.
        if calls.isEmpty, let thought = group.thoughtWithWords {
            return Text(thought.title)
        }
        var line = Text(ToolSummary.done(calls))
        if let diff = StepGroup(calls: calls).diff {
            line = Text("\(line)  \(DiffLabel.text(diff).bold())")
        }
        let denied = calls.filter { $0.permission?.answer == .denied }.count
        let failed = calls.filter { $0.state == .failed }.count - denied
        if denied > 0 {
            line = Text("\(line) · \(Text("denied").foregroundStyle(.dangerInk))")
        }
        if failed > 0 {
            line = Text("\(line) · \(Text("failed").foregroundStyle(.dangerInk))")
        }
        return line
    }
}

/// `+4 −1`, in green and red.
enum DiffLabel {
    static func text(_ diff: DiffStat) -> Text {
        let added = Text("+\(diff.added)").foregroundStyle(.successInk)
        let removed = Text("−\(diff.removed)").foregroundStyle(.dangerInk)
        return Text("\(added) \(removed)").monospacedDigit()
    }
}

/// The steps of a group, opened: each command with its first line of output, each edit with its
/// lines, each other step with what it worked on, and what Claude thought between them, where it
/// did. A tap on a step shows all of it.
private struct StepList: View {
    @Environment(SessionModel.self) private var model
    let group: StepGroup

    private enum Item: Identifiable {
        case call(ToolCall)
        case thought(Thought)

        var id: String {
            switch self {
            case .call(let call): call.toolUseId
            case .thought(let thought): thought.id
            }
        }
    }

    /// The ended steps in order, each thought before the step that came after it.
    private var items: [Item] {
        var thoughts = group.thoughts[...]
        var items: [Item] = []
        for (index, call) in group.calls.enumerated() {
            while let next = thoughts.first, next.position <= index {
                items.append(.thought(next))
                thoughts.removeFirst()
            }
            if call.state != .running {
                items.append(.call(call))
            }
        }
        items += thoughts.map(Item.thought)
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items) { item in
                switch item {
                case .call(let call): step(call)
                case .thought(let thought): ThoughtStep(thought: thought)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private func step(_ call: ToolCall) -> some View {
        switch ToolSummary.kind(of: call.tool) {
        case .plan:
            let count = model.transcript.toolInputs[call.toolUseId]?["todos"]?.array?.count ?? 0
            Label("Plan · \(count) steps", systemImage: "checklist")
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
        case .edit:
            EditPreview(call: call)
        default:
            Button {
                model.showDetails(for: call.toolUseId)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if call.tool != "Bash" {
                            Image(systemName: ToolSummary.symbol(tool: call.tool))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.inkSecondary)
                                .accessibilityHidden(true)
                        }
                        if let description = call.description {
                            // The words first; the command under them, a line of it.
                            VStack(alignment: .leading, spacing: 2) {
                                Text(description)
                                    .font(.subheadline)
                                    .foregroundStyle(.ink)
                                    .lineLimit(3)
                                Text("$ \(call.summary)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.inkSecondary)
                                    .lineLimit(1)
                            }
                            .multilineTextAlignment(.leading)
                        } else {
                            Text(call.tool == "Bash" ? "$ \(call.summary)" : call.summary.isEmpty ? ToolSummary.displayName(tool: call.tool) : call.summary)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.ink)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    if let preview = call.resultPreview {
                        Text(preview)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(call.state == .failed ? Color.dangerInk : Color.inkSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Show the whole step")
        }
    }
}

/// An edit, opened: the file, and its changed lines on green and red, to the whole diff.
private struct EditPreview: View {
    @Environment(SessionModel.self) private var model
    let call: ToolCall

    var body: some View {
        let lines = changedLines
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(call.summary)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let diff = call.diff {
                    DiffLabel.text(diff)
                        .font(.footnote.weight(.semibold))
                }
            }
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.prefix(4).enumerated()), id: \.offset) { _, line in
                        Text((line.kind == .added ? "+" : "−") + line.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.ink)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                            .background(Rectangle().fill(line.kind == .added ? Color.diffAdded : Color.diffRemoved))
                    }
                }
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
            }
            Button {
                model.showsChanges = true
            } label: {
                HStack {
                    lines.count > 4 ? Text("Full Diff · \(lines.count - 4) more") : Text("Full Diff")
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.accent)
                .frame(minHeight: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private var changedLines: [FileEdit.Line] {
        guard let input = model.transcript.toolInputs[call.toolUseId],
              let hunks = FileEdit.hunks(tool: call.tool, input: input)
        else { return [] }
        return hunks.flatMap(\.lines).filter { $0.kind != .kept }
    }
}

/// The step under way: what Claude does, shimmering, and under it what it runs; or, waiting for
/// you, what it asks.
private struct CurrentStep: View {
    @Environment(SessionModel.self) private var model
    let call: ToolCall

    var body: some View {
        Button {
            model.showDetails(for: call.toolUseId)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if call.isWaiting {
                        Circle()
                            .fill(.waiting)
                            .frame(width: 8, height: 8)
                            .frame(width: 15)
                        Text("Waiting for you: \(ToolSummary.question(tool: call.tool).dropLast().lowercased())")
                            .foregroundStyle(.waitingInk)
                    } else {
                        WorkingDot()
                        Text(ToolSummary.activity(call))
                            .shimmering()
                    }
                }
                .font(.subheadline.weight(.medium))
                if let description = call.description {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.leading, 23)
                } else if !call.summary.isEmpty, call.tool != "TodoWrite" {
                    Text(call.summary)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.leading, 23)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Show details")
    }
}

extension View {
    /// Gray words with a soft light passing over them, for what is under way. Still with Reduce
    /// Motion.
    func shimmering() -> some View {
        modifier(Shimmer())
    }
}

/// The light's place is worked out from the time of each frame, not animated with
/// `repeatForever`: an endless animation begun as the words appear takes along whatever else moves
/// then (a panel sliding in, the chat settling), and the words would go on moving with it.
private struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// One pass of the light, left to right.
    private static let period: TimeInterval = 2.4

    func body(content: Content) -> some View {
        content
            .foregroundStyle(.inkSecondary)
            .overlay {
                if !reduceMotion {
                    content
                        .foregroundStyle(.ink)
                        .mask {
                            TimelineView(.animation) { context in
                                GeometryReader { proxy in
                                    LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: proxy.size.width * 0.5)
                                        .offset(x: Self.phase(at: context.date) * proxy.size.width)
                                }
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
    }

    /// From before the words' start to past their end, as a share of their width.
    private static func phase(at date: Date) -> CGFloat {
        let progress = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
        return -0.6 + 1.7 * progress
    }
}
