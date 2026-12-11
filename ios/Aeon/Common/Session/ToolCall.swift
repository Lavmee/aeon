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
    /// What kind of call it is, for its words and its symbol.
    let tool: ToolTraits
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
    /// The files the call gave you, once it has: the chat shows them in place of the step.
    var given: GivenFiles?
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

/// The files a call gave you: what Claude says of them, the pictures among them, each by its
/// place on the Mac, and the others by path.
struct GivenFiles: Hashable, Sendable {
    let caption: String?
    let pictures: [LinePicture]
    let files: [String]
}

/// The steps Claude took between two things it said, as one line of the chat, as the desktop app
/// shows them: `Made a plan, ran a command ›`, open on a tap. The step in progress stands
/// under the line on its own, with what it runs.
struct StepGroup: Hashable, Sendable {
    var calls: [ToolCall]
    /// What Claude thought among the steps, each where it came.
    var thoughts: [Thought] = []
    var isExpanded = false

    /// The call, when the group is one that stands alone: a plan to approve, questions to answer,
    /// files given to look at.
    var lone: ToolCall? {
        guard calls.count == 1, let call = calls.first, call.tool.standsAlone else { return nil }
        return call
    }

    /// The thought alone, when Claude thought and then said something, with no step between: a
    /// row of its own.
    var loneThought: Thought? {
        calls.isEmpty ? thoughts.first : nil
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

/// Claude thinking without words to show before a step or an answer: only for how long. Its words,
/// when it gives them, are in the chat as the rest of what it says. Thoughts that came one after
/// another are one.
struct Thought: Hashable, Sendable {
    let id: String
    /// From the line before it to its own; `nil` when the transcript doesn't date them.
    var seconds: Int?
    /// How many of its group's calls came before it: where it stands among them.
    let position: Int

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

    /// A thought for 9 minutes, for VoiceOver.
    var spokenTitle: String {
        guard let seconds else { return String(localized: "Thought") }
        let value = max(1, seconds)
        if value < 60 { return String(localized: "Thought for \(value) seconds") }
        let minutes = value / 60
        return String(localized: "Thought for \(minutes) minutes")
    }
}

/// A thought whose words the transcript recorded, with its optional on-device translation and
/// whether the user switched it back to the original.
struct ThoughtText: Hashable, Sendable {
    let text: String
    var translation: String? = nil
    var showsOriginal = false

    var displayed: String {
        if let translation, !showsOriginal { return translation }
        return text
    }
}

/// Something Claude set going that works beside the chat: a command left running in the
/// background, or an agent.
struct BackgroundTask: Hashable, Sendable, Identifiable {
    typealias Kind = BackgroundWork.Kind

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
