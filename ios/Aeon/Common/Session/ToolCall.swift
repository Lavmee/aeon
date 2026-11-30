import AeonCore
import Foundation

/// A tool call of Claude's. The chat measures a message once per value, so everything that
/// changes its size lives here.
struct ToolCall: Hashable, Sendable {
    enum State: Hashable, Sendable {
        case running
        case done
        case failed
    }

    let toolUseId: String
    /// The raw tool name, e.g. `Bash` or `mcp__github__create_issue`.
    let tool: String
    let summary: String
    /// What a command does in words, as Claude described it when it ran it (`Build the app for
    /// the simulator`): the chat shows it over the command itself. None for other tools.
    var description: String? = nil
    var state: State
    /// First line of the result, shown under the summary.
    var resultPreview: String?
    /// Claude's request to run this call, and its answer.
    var permission: PermissionPrompt?
    /// Lines added and removed, for edits.
    var diff: DiffStat?
    /// What the person answered, for Claude's questions.
    var answers: [QuestionAnswer]?
    /// Claude's questions that no request here came for: asked on the Mac before this app
    /// watched the session, or kept there by the route the Mac was given.
    var isAskedElsewhere = false

    /// Waits for an answer from here or the Mac.
    var isWaiting: Bool {
        permission != nil && permission?.answer == nil
    }

    /// Claude's questions wait for an answer that can't be given here: they are asked on the Mac,
    /// or nowhere any more.
    var waitsElsewhere: Bool {
        guard state == .running else { return false }
        return switch permission?.answer {
        case .passedToMac, .resolvedOnMac, .expired: true
        // Answered here: the transcript has yet to say so.
        case .allowed, .denied: false
        case nil: permission == nil && isAskedElsewhere
        }
    }
}

/// The steps Claude took between two things it said, as one line of the chat, as the desktop app
/// shows them: `Made a plan, ran a command ›`, open on a tap. The step in progress stands
/// under the line on its own, with what it runs.
struct StepGroup: Hashable, Sendable {
    var calls: [ToolCall]
    /// What Claude thought among the steps, each where it came.
    var thoughts: [Thought] = []
    var isExpanded = false

    /// A plan to approve and questions to answer: each a message of its own, not a step.
    static func standsAlone(_ tool: String) -> Bool {
        tool == "ExitPlanMode" || tool == "AskUserQuestion"
    }

    /// The call, when the group is one that stands alone.
    var lone: ToolCall? {
        guard calls.count == 1, let call = calls.first, Self.standsAlone(call.tool) else { return nil }
        return call
    }

    /// The thought alone, when Claude thought and then said something, with no step between: a
    /// row of its own.
    var loneThought: Thought? {
        calls.isEmpty ? thoughts.first : nil
    }

    /// A thought among the steps with words to read: the group opens, even before a step has ended.
    var thoughtWithWords: Thought? {
        thoughts.first(where: \.hasWords)
    }

    /// The steps that have ended.
    var finished: [ToolCall] { calls.filter { $0.state != .running } }
    /// The step under way, if any: the last that hasn't ended.
    var current: ToolCall? { calls.last { $0.state == .running } }

    /// The lines the steps' edits added and removed, together.
    var diff: DiffStat? {
        let edits = finished.filter { $0.state == .done }.compactMap(\.diff)
        guard !edits.isEmpty else { return nil }
        return DiffStat(added: edits.reduce(0) { $0 + $1.added }, removed: edits.reduce(0) { $0 + $1.removed })
    }
}

/// What Claude thought before a step or an answer: its words, when Claude gave them, and for how
/// long. Thoughts that came one after another are one.
struct Thought: Hashable, Sendable {
    let id: String
    var text: String
    /// From the line before it to its own; `nil` when the transcript doesn't date them.
    var seconds: Int?
    /// How many of its group's calls came before it: where it stands among them.
    let position: Int
    /// Open on its own row, its words under it.
    var isOpen = false

    var hasWords: Bool { !text.isEmpty }

    /// `Thought for 9s`, `Thought for 1m 5s`.
    var title: String {
        guard let seconds else { return String(localized: "Thought") }
        return String(localized: "Thought for \(Self.duration(seconds))")
    }

    /// `9s`, `1m 5s`, `2m`.
    static func duration(_ seconds: Int) -> String {
        let seconds = max(1, seconds)
        guard seconds >= 60 else { return String(localized: "\(seconds)s") }
        let rest = seconds % 60
        return rest == 0 ? String(localized: "\(seconds / 60)m") : String(localized: "\(seconds / 60)m \(rest)s")
    }

    /// `Thought for 9 seconds`, for VoiceOver.
    var spokenTitle: String {
        guard let seconds else { return String(localized: "Thought") }
        let value = max(1, seconds)
        if value < 60 { return String(localized: "Thought for \(value) seconds") }
        let minutes = value / 60
        return String(localized: "Thought for \(minutes) minutes")
    }
}

/// Something Claude set going that works beside the chat: a command left running in the
/// background, or an agent.
struct BackgroundTask: Hashable, Sendable, Identifiable {
    enum Kind: Hashable, Sendable {
        case command
        case agent
    }

    enum State: Hashable, Sendable {
        case running
        case done
        case failed
        case stopped
    }

    /// The call that started it.
    let id: String
    let kind: Kind
    /// What it is for: the agent's or the command's description, or the command itself.
    let title: String
    /// Under the title: the agent's type, or the command when the title describes it.
    let detail: String?
    /// Left running when the call answered: its end comes later, as a notification.
    var inBackground: Bool
    var state: State
    let started: Date?
    /// When its end reached the transcript.
    var ended: Date?
    /// A command's exit code, when its end told it.
    var exitCode: Int?
}

/// One item of the plan Claude keeps with TodoWrite, or of the task list the desktop app shows.
struct PlanItem: Hashable, Sendable {
    enum Status: Hashable, Sendable {
        case pending
        case inProgress
        case done
    }

    let text: String
    /// How it reads while under way: `Checking the build`.
    let activeText: String
    let status: Status

    func with(_ status: Status) -> PlanItem {
        PlanItem(text: text, activeText: activeText, status: status)
    }
}

/// One of Claude's questions, and what the person answered.
struct QuestionAnswer: Hashable, Sendable {
    let question: String
    /// `nil` when it was left without an answer.
    let answer: String?

    /// The answers from the tool's result, which says them as `"question"="answer"`.
    static func parse(questions: [JSONValue], output: String) -> [QuestionAnswer] {
        questions.compactMap { item in
            guard let question = item["question"]?.string else { return nil }
            guard let start = output.range(of: "\"\(question)\"=\"") else { return QuestionAnswer(question: question, answer: nil) }
            let rest = output[start.upperBound...]
            // The answer ends at the quote that a separator or the end follows.
            let ends = ["\", \"", "\". ", "\"\n"].compactMap { rest.range(of: $0)?.lowerBound }
            let end = ends.min() ?? (rest.hasSuffix("\"") ? rest.index(before: rest.endIndex) : rest.endIndex)
            let answer = String(rest[..<end])
            return QuestionAnswer(question: question, answer: answer.isEmpty || answer == "[No preference]" ? nil : answer)
        }
    }
}
