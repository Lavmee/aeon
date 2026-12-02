import AeonCore
import Foundation

/// Tool calls in words: the line about one (`git status`, a path), what one does while it runs,
/// what a run of them did, what a decision about one asks.
enum ToolSummary {
    /// The line about a call.
    /// - Parameter cwd: the session's folder; paths inside it are shown relative to it.
    static func text(_ tool: Tool, cwd: String?) -> String {
        switch tool.line(cwd: cwd) {
        case .text(let text): text
        case .tasks(let count): String(localized: "Tasks: \(count)")
        }
    }

    /// What the call is for, in the words it was given: a command's or an agent's description.
    static func description(of tool: Tool) -> String? {
        if case .command(_, let description, _) = tool.kind { return description }
        return tool.args["description"]?.string
    }

    /// What Claude is doing now: `Running a command`, `Editing LocalStore.swift`.
    static func activity(_ call: ToolCall) -> String {
        let file = fileName(call.summary)
        return switch call.tool.activity {
        case .runningCommand: String(localized: "Running a command")
        case .checkingCommandOutput: String(localized: "Checking command output")
        case .stoppingCommand: String(localized: "Stopping a command")
        case .reading: file.map { String(localized: "Reading \($0)") } ?? String(localized: "Reading a file")
        case .editing: file.map { String(localized: "Editing \($0)") } ?? String(localized: "Editing a file")
        case .writing: file.map { String(localized: "Writing \($0)") } ?? String(localized: "Writing a file")
        case .searchingCode: String(localized: "Searching the code")
        case .openingPage: String(localized: "Opening a page")
        case .searchingWeb: String(localized: "Searching the web")
        case .agentWorking: String(localized: "An agent is working")
        case .makingPlan: String(localized: "Making a plan")
        case .stoppingTask: String(localized: "Stopping a task")
        case .checkingTaskOutput: String(localized: "Checking task output")
        case .openingArtifact: String(localized: "Opening an artifact")
        case .proposingPlan: String(localized: "Proposing a plan")
        case .askingQuestion: String(localized: "Asking a question")
        case .calling: String(localized: "Calling \(call.tool.name)")
        }
    }

    /// What a run of steps did, in one line: `Made a plan, ran a command`,
    /// `Read 3 files, searched 2 times`, `Edited build-xcframework.sh`.
    static func done(_ calls: [ToolCall]) -> String {
        var order: [StepKind] = []
        var byKind: [StepKind: [ToolCall]] = [:]
        for call in calls {
            let kind = call.tool.step
            if byKind[kind] == nil { order.append(kind) }
            byKind[kind, default: []].append(call)
        }
        let phrases = order.map { kind in phrase(kind, byKind[kind] ?? []) }
        let line = phrases.joined(separator: ", ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    private static func phrase(_ kind: StepKind, _ calls: [ToolCall]) -> String {
        let count = calls.count
        switch kind {
        case .plan:
            return String(localized: "made a plan")
        case .command:
            return count == 1 ? String(localized: "ran a command") : String(localized: "ran \(count) commands")
        case .read:
            let files = distinctFiles(calls)
            if files.count == 1, let file = files.first { return String(localized: "read \(file)") }
            return String(localized: "read \(max(files.count, count)) files")
        case .edit:
            let files = distinctFiles(calls)
            if files.count == 1, let file = files.first {
                return calls.allSatisfy(\.tool.isWrite) ? String(localized: "created \(file)") : String(localized: "edited \(file)")
            }
            let number = max(files.count, 1)
            return String(localized: "edited \(number) files")
        case .search:
            return count == 1 ? String(localized: "searched the code") : String(localized: "searched \(count) times")
        case .web:
            let pages = calls.filter(\.tool.isFetch).count
            let searches = count - pages
            var parts: [String] = []
            if pages > 0 { parts.append(pages == 1 ? String(localized: "opened a page") : String(localized: "opened \(pages) pages")) }
            if searches > 0 { parts.append(String(localized: "searched the web")) }
            return parts.joined(separator: ", ")
        case .agent:
            return count == 1 ? String(localized: "started an agent") : String(localized: "started \(count) agents")
        case .other:
            let names = Set(calls.map(\.tool.name))
            if names.count == 1, let tool = calls.first?.tool {
                return tool.deed.map(deed) ?? String(localized: "called \(tool.name)")
            }
            return String(localized: "called \(names.count) tools")
        }
    }

    /// What one tool of the others did, in the past: `stopped a background task`.
    private static func deed(_ deed: ToolDeed) -> String {
        switch deed {
        case .stoppedTask: String(localized: "stopped a background task")
        case .checkedTaskOutput: String(localized: "checked a task's output")
        case .openedSkill: String(localized: "opened a skill")
        case .openedArtifact: String(localized: "opened an artifact")
        case .messagedAgent: String(localized: "messaged an agent")
        }
    }

    /// The question the decision card asks: `Run the command?`.
    static func question(_ tool: ToolTraits) -> String {
        switch tool.ask {
        case .runCommand: String(localized: "Run the command?")
        case .stopCommand: String(localized: "Stop the command?")
        case .editFile: String(localized: "Edit the file?")
        case .writeFile: String(localized: "Write the file?")
        case .readFile: String(localized: "Read the file?")
        case .searchCode: String(localized: "Search the code?")
        case .openPage: String(localized: "Open the page?")
        case .searchWeb: String(localized: "Search the web?")
        case .startAgent: String(localized: "Start an agent?")
        case .proceedWithPlan: String(localized: "Proceed with the plan?")
        case .answerQuestion: String(localized: "Answer the question?")
        case .call: String(localized: "Call \(tool.name)?")
        }
    }

    /// What the deny-with-a-note card is titled: `Deny Command`.
    static func denial(_ tool: ToolTraits) -> String {
        switch tool.step {
        case .command: String(localized: "Deny Command")
        case .edit: String(localized: "Deny Edit")
        case .web: String(localized: "Deny Request")
        case .agent: String(localized: "Deny Agent")
        default: String(localized: "Deny")
        }
    }

    /// The last part of a path, as a step names a file.
    static func fileName(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? nil : name
    }

    private static func distinctFiles(_ calls: [ToolCall]) -> [String] {
        var seen = Set<String>()
        return calls.compactMap { fileName($0.summary) }.filter { seen.insert($0).inserted }
    }
}

extension StepKind {
    var symbol: String {
        switch self {
        case .plan: "checklist"
        case .read: "doc.text"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .agent: "person.2"
        case .other: "puzzlepiece.extension"
        case .command: "apple.terminal"
        case .edit: "pencil"
        }
    }
}
