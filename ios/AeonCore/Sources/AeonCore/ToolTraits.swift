import Foundation

/// What the app tells of a tool call, apart from the words themselves: the kind of step it is,
/// what it does while it runs, what a decision about it asks, what it did. The apps put these in
/// words; a call keeps them, small, where the chat measures its rows.
public struct ToolTraits: Sendable, Hashable {
    /// The tool's name, as a person reads it.
    public let name: String
    public let step: StepKind
    public let activity: ToolActivity
    public let ask: ToolAsk
    /// What it did, said of a run of calls of this one tool among the other steps.
    public let deed: ToolDeed?
    /// A shell command: the chat shows it as typed, after `$`.
    public let isCommand: Bool
    /// Writes a whole file: a run of those created files rather than edited them.
    public let isWrite: Bool
    /// Opens a page, rather than searching the web.
    public let isFetch: Bool
    /// Sets an agent going.
    public let isAgent: Bool
    /// Writes a to-do list: its line is the list.
    public let isTodo: Bool
    /// A plan to approve, questions to answer, or files given to look at: each a message of its
    /// own, not a step.
    public let lone: Lone?

    /// A call that is a message of its own in the chat.
    public enum Lone: Sendable, Hashable {
        case plan
        case questions
        /// Files the agent gave the person: the pictures among them, and the others by name.
        case files
    }

    public var standsAlone: Bool { lone != nil }

    public init(_ tool: Tool) {
        name = tool.name
        step = Self.step(tool.kind)
        activity = Self.activity(tool.kind)
        ask = Self.ask(tool.kind)
        deed = Self.deed(tool.kind)
        switch tool.kind {
        case .command: isCommand = true
        default: isCommand = false
        }
        switch tool.kind {
        case .write: isWrite = true
        default: isWrite = false
        }
        isFetch = tool.kind == .fetch
        switch tool.kind {
        case .agent: isAgent = true
        default: isAgent = false
        }
        switch tool.kind {
        case .todo: isTodo = true
        default: isTodo = false
        }
        lone = tool.lone
    }

    private static func step(_ kind: ToolKind) -> StepKind {
        switch kind {
        case .command, .taskControl(_, of: .command): .command
        case .read: .read
        case .edit, .write: .edit
        case .search: .search
        case .fetch, .webSearch: .web
        case .agent: .agent
        case .todo: .plan
        default: .other
        }
    }

    private static func activity(_ kind: ToolKind) -> ToolActivity {
        switch kind {
        case .command: .runningCommand
        case .taskControl(.output, of: .command): .checkingCommandOutput
        case .taskControl(.stop, of: .command): .stoppingCommand
        case .taskControl(.output, of: .task): .checkingTaskOutput
        case .taskControl(.stop, of: .task): .stoppingTask
        case .read: .reading
        case .edit: .editing
        case .write: .writing
        case .search: .searchingCode
        case .fetch: .openingPage
        case .webSearch: .searchingWeb
        case .agent: .agentWorking
        case .todo: .makingPlan
        case .artifact: .openingArtifact
        case .plan: .proposingPlan
        case .question: .askingQuestion
        default: .calling
        }
    }

    private static func ask(_ kind: ToolKind) -> ToolAsk {
        switch kind {
        case .command: .runCommand
        case .taskControl(.stop, of: .command): .stopCommand
        case .edit: .editFile
        case .write: .writeFile
        case .read: .readFile
        case .search: .searchCode
        case .fetch: .openPage
        case .webSearch: .searchWeb
        case .agent: .startAgent
        case .plan: .proceedWithPlan
        case .question: .answerQuestion
        default: .call
        }
    }

    private static func deed(_ kind: ToolKind) -> ToolDeed? {
        switch kind {
        case .taskControl(.stop, _): .stoppedTask
        case .taskControl(.output, _): .checkedTaskOutput
        case .skill: .openedSkill
        case .artifact: .openedArtifact
        case .message: .messagedAgent
        default: nil
        }
    }
}

/// What a step does, for its symbol and the words that tell of a run of steps; in the order a
/// run is named after, the weightiest last.
public enum StepKind: Int, Comparable, Sendable, Hashable {
    case plan, read, search, web, agent, other, command, edit

    public static func < (lhs: StepKind, rhs: StepKind) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What a call does while it runs: `Running a command`, `Editing <file>`.
public enum ToolActivity: Sendable, Hashable {
    case runningCommand, checkingCommandOutput, stoppingCommand, checkingTaskOutput, stoppingTask
    /// Of the file the call names.
    case reading, editing, writing
    case searchingCode, openingPage, searchingWeb, agentWorking, makingPlan, openingArtifact, proposingPlan, askingQuestion
    /// Calling the tool by its name.
    case calling
}

/// What a decision about a call asks: `Run the command?`.
public enum ToolAsk: Sendable, Hashable {
    case runCommand, stopCommand, editFile, writeFile, readFile, searchCode, openPage, searchWeb, startAgent
    case proceedWithPlan, answerQuestion
    /// Calling the tool by its name.
    case call
}

/// What a call of a tool among the other steps did: `stopped a background task`.
public enum ToolDeed: Sendable, Hashable {
    case stoppedTask, checkedTaskOutput, openedSkill, openedArtifact, messagedAgent
}

/// The one line about a call, before it is put in words.
public enum CallLine: Sendable, Hashable {
    case text(String)
    /// A to-do list of this many items.
    case tasks(Int)
}

/// Work a call sets going beside the chat: a command left running in the background, or an agent.
public struct BackgroundWork: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case command
        case agent
    }

    public let kind: Kind
    /// What it is for: the agent's or the command's description, or the command itself; none for an
    /// agent without a description.
    public let title: String?
    /// Under the title: the agent's type, or the command when the title describes it.
    public let detail: String?
    /// Left running when the call answered: its end comes later.
    public let inBackground: Bool
}

public extension Tool {
    /// A plan to approve, or questions to answer: a message of its own, and a decision about it
    /// is answered in words of its own. Files given to the person are a message of their own too.
    var lone: ToolTraits.Lone? {
        switch kind {
        case .plan: .plan
        case .question: .questions
        case .files: .files
        default: nil
        }
    }

    /// The plan the call puts to the person, if it is one.
    var planText: String? {
        guard case .plan(let text) = kind else { return nil }
        return text
    }

    /// The questions the call asks, if it asks any.
    var questions: [Question] {
        guard case .question(let questions) = kind else { return [] }
        return questions
    }

    /// The line about the call: what its subject names (a path relative to `cwd`), an agent's type
    /// and task, a to-do list's size.
    func line(cwd: String?) -> CallLine {
        switch (subject, kind) {
        case (.path(let path), _): .text(PathFormatting.relative(path, to: cwd))
        case (.text(let text), _): .text(text)
        case (nil, .agent(let type, let description, _)): .text([type, description].compactMap { $0 }.joined(separator: " · "))
        case (nil, .todo(let items)): .tasks(items.count)
        default: .text("")
        }
    }

    /// A command's description, one line of it.
    var commandDescription: String? {
        guard case .command(_, let description?, _) = kind else { return nil }
        let line = description.split(separator: "\n", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : String(line.prefix(160))
    }

    /// Not a step of the agent's work: the task list the person follows, the turn's next-step box,
    /// the agent's own business.
    var isHidden: Bool {
        switch kind {
        case .progress, .nextStep, .internal: true
        default: false
        }
    }

    /// What the call sets going beside the chat, if anything.
    var backgroundWork: BackgroundWork? {
        func described(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        switch kind {
        case .command(let command, let description, true):
            let description = described(description)
            return BackgroundWork(kind: .command, title: description ?? command, detail: description == nil ? nil : command, inBackground: true)
        case .agent(let type, let description, let inBackground):
            return BackgroundWork(kind: .agent, title: described(description), detail: type, inBackground: inBackground)
        default:
            return nil
        }
    }
}
