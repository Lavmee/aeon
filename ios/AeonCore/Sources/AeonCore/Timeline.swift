import Foundation

// The timeline: a session's conversation as the app draws it, whatever agent had it. Mirrors
// `proto/src/timeline.rs`. What a newer Mac adds that this app doesn't know reads as `unknown`
// (`other` for a tool), so that the rest is still drawn.

/// One line of the agent's record of a session. Every line has one, an empty one for a line with
/// nothing to draw: the numbers count the agent's lines.
public struct TimelineRecord: Decodable, Sendable, Hashable {
    public let line: UInt64
    /// When the line was written; none for a line with nothing to draw.
    public let time: Date?
    public let items: [TimelineItem]
    public let meta: RecordMeta

    public init(line: UInt64, time: Date? = nil, items: [TimelineItem] = [], meta: RecordMeta = RecordMeta()) {
        self.line = line
        self.time = time
        self.items = items
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case line, time, items, meta
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        line = try c.decode(UInt64.self, forKey: .line)
        time = try c.decodeIfPresent(String.self, forKey: .time).flatMap(Self.date)
        items = try c.decodeIfPresent([TimelineItem].self, forKey: .items) ?? []
        meta = try c.decodeIfPresent(RecordMeta.self, forKey: .meta) ?? RecordMeta()
    }

    /// An RFC 3339 time, with or without fractions of a second.
    static func date(_ stamp: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(stamp)
    }
}

/// What a record tells beside the chat.
public struct RecordMeta: Decodable, Sendable, Hashable {
    /// A compaction of the context, and how many tokens the context had before it, when told.
    public struct Compaction: Sendable, Hashable {
        public let preTokens: Int?

        public init(preTokens: Int?) {
            self.preTokens = preTokens
        }
    }

    /// The folder the agent works in: paths inside it read relative to it.
    public var cwd: String?
    /// The git branch checked out there.
    public var branch: String?
    /// How much of the context window the agent's answer was given, in tokens.
    public var contextTokens: Int?
    /// The context was compacted here: it is empty until the next answer.
    public var compacted: Compaction?

    public init(cwd: String? = nil, branch: String? = nil, contextTokens: Int? = nil, compacted: Compaction? = nil) {
        self.cwd = cwd
        self.branch = branch
        self.contextTokens = contextTokens
        self.compacted = compacted
    }

    private enum CodingKeys: String, CodingKey {
        case cwd, branch, compacted
        case contextTokens = "context_tokens"
    }

    private enum CompactionKeys: String, CodingKey {
        case preTokens = "pre_tokens"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        contextTokens = try c.decodeIfPresent(Double.self, forKey: .contextTokens).map { Int($0) }
        if c.contains(.compacted) {
            let compaction = try c.nestedContainer(keyedBy: CompactionKeys.self, forKey: .compacted)
            compacted = Compaction(preTokens: try compaction.decodeIfPresent(Double.self, forKey: .preTokens).map { Int($0) })
        }
    }
}

/// One thing a record adds to the chat, in the order the line has them.
public enum TimelineItem: Decodable, Sendable, Hashable {
    /// What the person said, and the pictures they sent with it.
    case user(String, pictures: [PicturePlace])
    /// What the agent said.
    case text(String)
    /// What the agent thought before it went on; empty when it kept the words to itself.
    case thinking(String)
    case call(id: String, tool: Tool)
    case result(CallResult)
    /// A line of the chat that nobody said.
    case notice(TimelineNotice)
    /// Work a call left in the background ended: the call, how, and a command's exit code.
    case taskEnded(call: String, status: TaskStatus, exitCode: Int?)
    /// An error cut the turn short: its kind (`rate_limit`, `authentication_failed`, …) and the
    /// agent's words for it, shown as the agent's.
    case turnError(kind: String, text: String)
    /// The turn ended as it should, this long after it started, in ms by the agent's own clock.
    /// Claude Code's records give none: the end of a turn this app ran comes with the run.
    case turnEnded(durationMs: UInt64)
    /// A kind from a newer Mac.
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type, text, pictures, id, tool, notice, call, status, kind
        case exitCode = "exit_code"
        case durationMs = "duration_ms"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "user":
            self = .user(try c.decode(String.self, forKey: .text), pictures: try c.decodeIfPresent([PicturePlace].self, forKey: .pictures) ?? [])
        case "text":
            self = .text(try c.decode(String.self, forKey: .text))
        case "thinking":
            self = .thinking(try c.decode(String.self, forKey: .text))
        case "call":
            self = .call(id: try c.decode(String.self, forKey: .id), tool: try c.decode(Tool.self, forKey: .tool))
        case "result":
            self = .result(try CallResult(from: decoder))
        case "notice":
            self = .notice(try c.decode(TimelineNotice.self, forKey: .notice))
        case "task_ended":
            self = .taskEnded(call: try c.decode(String.self, forKey: .call), status: try c.decode(TaskStatus.self, forKey: .status),
                              exitCode: try c.decodeIfPresent(Int.self, forKey: .exitCode))
        case "turn_error":
            self = .turnError(kind: try c.decode(String.self, forKey: .kind), text: try c.decode(String.self, forKey: .text))
        case "turn_ended":
            self = .turnEnded(durationMs: try c.decode(UInt64.self, forKey: .durationMs))
        default:
            self = .unknown
        }
    }
}

/// A picture in a record, by its number among the record's pictures, and its size in pixels when
/// the Mac told it. The Mac sends records without the pictures' bytes; the number asks for them.
public struct PicturePlace: Decodable, Sendable, Hashable {
    public let index: Int
    public var width: Int?
    public var height: Int?
    /// The file it is on the Mac, for a picture the agent gave the person: it is named by it.
    public var path: String?

    public init(index: Int, width: Int? = nil, height: Int? = nil, path: String? = nil) {
        self.index = index
        self.width = width
        self.height = height
        self.path = path
    }

    /// Width over height.
    public var aspect: CGFloat? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }
}

/// What a call gave back.
public struct CallResult: Decodable, Sendable, Hashable {
    /// The call's id.
    public let call: String
    public let isError: Bool
    public let output: String
    /// What an edit did to the file, numbered; `[]` for a file the edit made. None when the result
    /// doesn't say.
    public let hunks: [Hunk]?
    public let pictures: [PicturePlace]
    /// The files the call gave the person that aren't pictures, by path. The pictures it gave are
    /// among `pictures`, each with its `path`.
    public let files: [String]
    /// The person's answers to the agent's questions, by the question's words.
    public let answers: [QuestionAnswer]?
    /// The call's work goes on in the background: its end comes later, as `taskEnded`.
    public let inBackground: Bool

    public init(call: String, isError: Bool = false, output: String = "", hunks: [Hunk]? = nil, pictures: [PicturePlace] = [],
                files: [String] = [], answers: [QuestionAnswer]? = nil, inBackground: Bool = false) {
        self.call = call
        self.isError = isError
        self.output = output
        self.hunks = hunks
        self.pictures = pictures
        self.files = files
        self.answers = answers
        self.inBackground = inBackground
    }

    private enum CodingKeys: String, CodingKey {
        case call, error, output, hunks, pictures, files, answers, background
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        call = try c.decode(String.self, forKey: .call)
        isError = try c.decodeIfPresent(Bool.self, forKey: .error) ?? false
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        hunks = try c.decodeIfPresent([Hunk].self, forKey: .hunks)
        pictures = try c.decodeIfPresent([PicturePlace].self, forKey: .pictures) ?? []
        files = try c.decodeIfPresent([String].self, forKey: .files) ?? []
        answers = try c.decodeIfPresent([QuestionAnswer].self, forKey: .answers)
        inBackground = try c.decodeIfPresent(Bool.self, forKey: .background) ?? false
    }
}

/// A part of a file an edit changed, as a unified diff has it.
public struct Hunk: Decodable, Sendable, Hashable {
    /// Where it starts in the file before the edit and after it, and how many lines it spans in each.
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    /// Its lines, each with its mark: `-` removed, `+` added, a space kept; a `\` line tells of the
    /// line before it.
    public let lines: [String]

    public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, lines: [String]) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }

    private enum CodingKeys: String, CodingKey {
        case lines
        case oldStart = "old_start"
        case oldCount = "old_count"
        case newStart = "new_start"
        case newCount = "new_count"
    }
}

/// One of the agent's questions, and what the person answered.
public struct QuestionAnswer: Decodable, Sendable, Hashable {
    public let question: String
    /// `nil` when it was left without an answer.
    public let answer: String?

    public init(question: String, answer: String?) {
        self.question = question
        self.answer = answer
    }

    /// The answer to each of `questions`, from those given.
    public static func answers(to questions: [Question], from given: [QuestionAnswer]?) -> [QuestionAnswer] {
        questions.map { asked in
            QuestionAnswer(question: asked.question, answer: given?.first { $0.question == asked.question }?.answer)
        }
    }
}

/// A line of the chat that nobody said.
public enum TimelineNotice: Decodable, Sendable, Hashable {
    /// Someone stopped the turn.
    case interrupted
    /// The context was compacted.
    case compacted
    /// What a command of the agent's own printed (`/model`).
    case commandOutput(String)
    /// Work left in the background ended: its name, when told, and how.
    case task(name: String?, status: TaskStatus)
    /// Another agent reported back (its name), or another session sent a message.
    case report(from: String?)
    case unknown

    private enum CodingKeys: String, CodingKey {
        case kind, text, name, status, from
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "interrupted": self = .interrupted
        case "compacted": self = .compacted
        case "command_output": self = .commandOutput(try c.decode(String.self, forKey: .text))
        case "task": self = .task(name: try c.decodeIfPresent(String.self, forKey: .name), status: try c.decode(TaskStatus.self, forKey: .status))
        case "report": self = .report(from: try c.decodeIfPresent(String.self, forKey: .from))
        default: self = .unknown
        }
    }
}

/// How work in the background ended.
public enum TaskStatus: Decodable, Sendable, Hashable {
    /// It ended by itself; a command's exit code says whether it went well.
    case finished
    case failed
    /// Someone stopped it.
    case stopped

    public init(from decoder: any Decoder) throws {
        self = switch try decoder.singleValueContainer().decode(String.self) {
        case "failed": .failed
        case "stopped": .stopped
        default: .finished
        }
    }
}

/// A tool call, as the app tells of it.
public struct Tool: Decodable, Sendable, Hashable {
    /// The agent's name for the tool, as a person reads it: `Bash`, `github · create_issue`.
    public let name: String
    /// What one line about the call names it by.
    public let subject: Subject?
    public let kind: ToolKind
    /// The arguments it was given, as the agent names them, for its details; empty when the kind
    /// holds the call.
    public let args: [String: JSONValue]

    public init(name: String, subject: Subject? = nil, kind: ToolKind = .other, args: [String: JSONValue] = [:]) {
        self.name = name
        self.subject = subject
        self.kind = kind
        self.args = args
    }

    private enum CodingKeys: String, CodingKey {
        case name, subject, args
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        subject = try c.decodeIfPresent(Subject.self, forKey: .subject)
        kind = try ToolKind(from: decoder)
        args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args) ?? [:]
    }
}

/// What a call is about, in one line.
public enum Subject: Decodable, Sendable, Hashable {
    /// A file or folder: shown relative to the session's folder.
    case path(String)
    case text(String)

    private enum CodingKeys: String, CodingKey {
        case path, text
    }

    /// The path or the text, as the agent gave it.
    public var line: String {
        switch self {
        case .path(let path): path
        case .text(let text): text
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let path = try c.decodeIfPresent(String.self, forKey: .path) {
            self = .path(path)
        } else {
            self = .text(try c.decode(String.self, forKey: .text))
        }
    }
}

/// What kind of work a call does, with what the app needs of it.
public enum ToolKind: Decodable, Sendable, Hashable {
    /// Runs a shell command: what it does in words, as the agent described it, and whether it was
    /// left running in the background.
    case command(String, description: String?, inBackground: Bool)
    /// Looks at the output of work left in the background, or stops it.
    case taskControl(TaskAction, of: TaskTarget)
    case read
    /// Changes a file: what it replaced and with what, when the call says.
    case edit([TextEdit]?)
    /// Writes a whole file.
    case write(content: String)
    case search
    case fetch
    case webSearch
    /// Sets an agent going: its type, what it was sent to do, whether it works in the background.
    case agent(type: String?, description: String?, inBackground: Bool)
    /// Writes the agent's to-do list, all of it.
    case todo([PlanItem])
    case question([Question])
    /// Proposes a plan to approve.
    case plan(String)
    /// Updates the task list the person follows.
    case progress(PlanUpdate)
    /// Ends the turn with a recap and, maybe, a question with answers to pick.
    case nextStep(recap: String, ask: String?, replies: [String])
    /// Gives the person files to look at: what the agent says of them, and their paths as it
    /// named them. What it gave comes with the result (its `pictures` and `files`).
    case files(caption: String?, paths: [String])
    case artifact
    case skill
    /// Messages another agent.
    case message
    /// The agent's own business rather than a step of its work: not shown.
    case `internal`
    /// Any other tool, and a kind from a newer Mac.
    case other

    public enum TaskAction: String, Decodable, Sendable, Hashable {
        case output, stop
    }

    /// Whose work a `taskControl` call is about: a shell command's, or any task's.
    public enum TaskTarget: String, Decodable, Sendable, Hashable {
        case command, task
    }

    private enum CodingKeys: String, CodingKey {
        case kind, command, description, background, action, target, edits, content, agent, items, questions, plan
        case advance, done, start, recap, ask, replies, caption, paths
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let flag = { (key: CodingKeys) in try c.decodeIfPresent(Bool.self, forKey: key) ?? false }
        self = switch try c.decode(String.self, forKey: .kind) {
        case "command":
            .command(try c.decode(String.self, forKey: .command), description: try c.decodeIfPresent(String.self, forKey: .description),
                     inBackground: try flag(.background))
        case "task_control":
            .taskControl(try c.decode(TaskAction.self, forKey: .action), of: try c.decode(TaskTarget.self, forKey: .target))
        case "read": .read
        case "edit": .edit(try c.decodeIfPresent([TextEdit].self, forKey: .edits))
        case "write": .write(content: try c.decode(String.self, forKey: .content))
        case "search": .search
        case "fetch": .fetch
        case "web_search": .webSearch
        case "agent":
            .agent(type: try c.decodeIfPresent(String.self, forKey: .agent), description: try c.decodeIfPresent(String.self, forKey: .description),
                   inBackground: try flag(.background))
        case "todo": .todo(try c.decode([PlanItem].self, forKey: .items))
        case "question": .question(try c.decode([Question].self, forKey: .questions))
        case "plan": .plan(try c.decode(String.self, forKey: .plan))
        case "progress":
            .progress(PlanUpdate(items: try c.decodeIfPresent([PlanItem].self, forKey: .items), advance: try flag(.advance),
                                 done: try c.decodeIfPresent([Int].self, forKey: .done) ?? [], start: try c.decodeIfPresent(Int.self, forKey: .start)))
        case "next_step":
            .nextStep(recap: try c.decodeIfPresent(String.self, forKey: .recap) ?? "", ask: try c.decodeIfPresent(String.self, forKey: .ask),
                      replies: try c.decodeIfPresent([String].self, forKey: .replies) ?? [])
        case "files":
            .files(caption: try c.decodeIfPresent(String.self, forKey: .caption), paths: try c.decodeIfPresent([String].self, forKey: .paths) ?? [])
        case "artifact": .artifact
        case "skill": .skill
        case "message": .message
        case "internal": .internal
        default: .other
        }
    }
}

/// One replacement in a file.
public struct TextEdit: Decodable, Sendable, Hashable {
    public let old: String
    public let new: String

    public init(old: String, new: String) {
        self.old = old
        self.new = new
    }
}

/// An item of a to-do list, or of the task list the person follows.
public struct PlanItem: Decodable, Sendable, Hashable {
    public enum Status: String, Decodable, Sendable, Hashable {
        case pending
        case inProgress = "in_progress"
        case done
    }

    public let text: String
    /// How it reads while under way: `Checking the build`.
    public let activeText: String
    public let status: Status

    public init(text: String, activeText: String? = nil, status: Status) {
        self.text = text
        self.activeText = activeText ?? text
        self.status = status
    }

    public func with(_ status: Status) -> PlanItem {
        PlanItem(text: text, activeText: activeText, status: status)
    }

    private enum CodingKeys: String, CodingKey {
        case text, status
        case activeText = "active_text"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        activeText = try c.decodeIfPresent(String.self, forKey: .activeText) ?? text
        status = (try? c.decode(Status.self, forKey: .status)) ?? .pending
    }
}

/// A change to the task list the person follows: a whole new list, or the next item started, or
/// items marked done and one started, by their numbers from 1.
public struct PlanUpdate: Sendable, Hashable {
    public let items: [PlanItem]?
    public let advance: Bool
    public let done: [Int]
    public let start: Int?

    public init(items: [PlanItem]? = nil, advance: Bool = false, done: [Int] = [], start: Int? = nil) {
        self.items = items
        self.advance = advance
        self.done = done
        self.start = start
    }

    /// The list after the change.
    public func applied(to plan: [PlanItem]) -> [PlanItem] {
        if let items { return items }
        var plan = plan
        if advance {
            let current = plan.firstIndex { $0.status == .inProgress }
            if let current { plan[current] = plan[current].with(.done) }
            let from = current.map { $0 + 1 } ?? 0
            if from < plan.count, let next = plan[from...].firstIndex(where: { $0.status == .pending }) {
                plan[next] = plan[next].with(.inProgress)
            }
        }
        for number in done where plan.indices.contains(number - 1) {
            plan[number - 1] = plan[number - 1].with(.done)
        }
        if let start, plan.indices.contains(start - 1) {
            plan[start - 1] = plan[start - 1].with(.inProgress)
        }
        return plan
    }
}

/// One of the agent's questions.
public struct Question: Decodable, Sendable, Hashable {
    public struct Option: Decodable, Sendable, Hashable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public let question: String
    /// A short title over it.
    public let header: String?
    public let options: [Option]
    /// Several options may be picked.
    public let isMulti: Bool

    public init(question: String, header: String? = nil, options: [Option] = [], isMulti: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.isMulti = isMulti
    }

    private enum CodingKeys: String, CodingKey {
        case question, header, options
        case isMulti = "multi_select"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        header = try c.decodeIfPresent(String.self, forKey: .header)
        options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
        isMulti = try c.decodeIfPresent(Bool.self, forKey: .isMulti) ?? false
    }
}
