import AeonCore
import Foundation

/// How a tool call reads in one line: `git status` for Bash, a path for Edit.
enum ToolSummary {
    private static let preferredKeys = [
        "command", "file_path", "notebook_path", "path", "pattern", "url", "query",
        "description", "prompt", "skill", "subagent_type",
    ]

    /// - Parameter cwd: the session's folder; paths inside it are shown relative to it.
    static func text(tool: String, input: JSONValue, cwd: String? = nil) -> String {
        switch tool {
        case "Bash":
            if let command = input["command"]?.string {
                return withoutCd(command.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? command)
            }
        case "TaskStop", "TaskOutput", "KillShell", "BashOutput":
            // Its words say what it did; the id of the task says nothing.
            return ""
        case "Artifact":
            let what = input["path"]?.string ?? input["title"]?.string ?? input["file_path"]?.string.map { URL(fileURLWithPath: $0).lastPathComponent }
            return what ?? ""
        default:
            break
        }
        if tool == "Task" || tool == "Agent" {
            let kind = input["subagent_type"]?.string
            let what = input["description"]?.string
            return [kind, what].compactMap { $0 }.joined(separator: " · ")
        }
        for key in preferredKeys {
            if let value = input[key]?.string, !value.isEmpty {
                let line = value.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? value
                return key.hasSuffix("path") ? PathFormatting.relative(line, to: cwd) : line
            }
        }
        if tool == "TodoWrite", let todos = input["todos"]?.array {
            return String(localized: "Tasks: \(todos.count)")
        }
        // Something short it was given to name the call, rather than its raw JSON.
        for key in ["title", "name", "action", "id"] {
            if let value = input[key]?.string, !value.isEmpty, !value.contains("\n") {
                return String(value.prefix(120))
            }
        }
        return ""
    }

    /// A command's description in words, when Claude gave one: one line of it.
    static func description(tool: String, input: JSONValue) -> String? {
        guard tool == "Bash", let text = input["description"]?.string else { return nil }
        let line = text.split(separator: "\n", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : String(line.prefix(160))
    }

    /// The tools that only serve Claude itself, not steps of its work: the desktop app's own
    /// interface, the loading of other tools' definitions.
    static func isHidden(_ tool: String) -> Bool {
        isDesktopApp(tool) || tool == "ToolSearch"
    }

    /// The call that sets a subagent going, by its old name and its new.
    static func isAgent(_ tool: String) -> Bool {
        tool == "Task" || tool == "Agent"
    }

    /// `swift build` of `cd /Users/me/app && swift build`: the folder it goes to says little.
    static func withoutCd(_ command: String) -> String {
        guard let match = command.firstMatch(of: /^\s*cd\s+("[^"]*"|'[^']*'|\S+)\s*(&&|;)\s*/) else { return command }
        let rest = String(command[match.range.upperBound...])
        return rest.isEmpty ? command : withoutCd(rest)
    }

    /// What one tool of the others did, in the past: `stopped a background task`.
    private static func pastTense(_ tool: String) -> String? {
        switch tool {
        case "TaskStop", "KillShell": String(localized: "stopped a background task")
        case "TaskOutput", "BashOutput": String(localized: "checked a task's output")
        case "Skill": String(localized: "opened a skill")
        case "Artifact": String(localized: "opened an artifact")
        case "SendMessage": String(localized: "messaged an agent")
        default: nil
        }
    }

    /// The desktop app's task list, kept by Claude in the app.
    static let taskListTool = "mcp__ccd_turn__update_plan"
    /// The desktop app's next-step box, which also checks the task list off.
    static let wrapUpTool = "mcp__ccd_turn__wrap_up"

    /// A tool of the desktop app's own interface, not a step of Claude's work.
    static func isDesktopApp(_ tool: String) -> Bool {
        tool.hasPrefix("mcp__ccd_turn__")
    }

    static func symbol(tool: String) -> String {
        kind(of: tool).symbol
    }

    /// `mcp__github__create_issue` → `github · create_issue`; other names stay as they are.
    static func displayName(tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        let parts = tool.dropFirst(5).components(separatedBy: "__")
        guard parts.count >= 2 else { return String(tool.dropFirst(5)) }
        return "\(parts[0]) · \(parts.dropFirst().joined(separator: "__"))"
    }

    // MARK: Steps in words

    /// What a tool does, for the words that tell of it.
    enum Kind: Int, Comparable {
        // In the order a group of steps is named after: the weightiest last.
        case plan, read, search, web, agent, other, command, edit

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

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    static func kind(of tool: String) -> Kind {
        switch tool {
        case "Bash", "BashOutput", "KillShell": .command
        case "Read", "NotebookRead": .read
        case "Edit", "MultiEdit", "Write", "NotebookEdit": .edit
        case "Grep", "Glob": .search
        case "WebFetch", "WebSearch": .web
        case "Task", "Agent": .agent
        case "TodoWrite": .plan
        default: .other
        }
    }

    /// What Claude is doing now: `Running a command`, `Editing LocalStore.swift`.
    static func activity(_ call: ToolCall) -> String {
        let file = fileName(call.summary)
        switch call.tool {
        case "Bash": return String(localized: "Running a command")
        case "BashOutput": return String(localized: "Checking command output")
        case "KillShell": return String(localized: "Stopping a command")
        case "Read", "NotebookRead": return file.map { String(localized: "Reading \($0)") } ?? String(localized: "Reading a file")
        case "Edit", "MultiEdit", "NotebookEdit": return file.map { String(localized: "Editing \($0)") } ?? String(localized: "Editing a file")
        case "Write": return file.map { String(localized: "Writing \($0)") } ?? String(localized: "Writing a file")
        case "Grep", "Glob": return String(localized: "Searching the code")
        case "WebFetch": return String(localized: "Opening a page")
        case "WebSearch": return String(localized: "Searching the web")
        case "Task", "Agent": return String(localized: "An agent is working")
        case "TodoWrite": return String(localized: "Making a plan")
        case "TaskStop": return String(localized: "Stopping a task")
        case "TaskOutput": return String(localized: "Checking task output")
        case "Artifact": return String(localized: "Opening an artifact")
        case "ExitPlanMode": return String(localized: "Proposing a plan")
        case "AskUserQuestion": return String(localized: "Asking a question")
        default: return String(localized: "Calling \(displayName(tool: call.tool))")
        }
    }

    /// What a run of steps did, in one line: `Made a plan, ran a command`,
    /// `Read 3 files, searched 2 times`, `Edited build-xcframework.sh`.
    static func done(_ calls: [ToolCall]) -> String {
        var order: [Kind] = []
        var byKind: [Kind: [ToolCall]] = [:]
        for call in calls {
            let kind = kind(of: call.tool)
            if byKind[kind] == nil { order.append(kind) }
            byKind[kind, default: []].append(call)
        }
        let phrases = order.map { kind in phrase(kind, byKind[kind] ?? []) }
        let line = phrases.joined(separator: ", ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    private static func phrase(_ kind: Kind, _ calls: [ToolCall]) -> String {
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
                return calls.allSatisfy { $0.tool == "Write" } ? String(localized: "created \(file)") : String(localized: "edited \(file)")
            }
            let number = max(files.count, 1)
            return String(localized: "edited \(number) files")
        case .search:
            return count == 1 ? String(localized: "searched the code") : String(localized: "searched \(count) times")
        case .web:
            let pages = calls.filter { $0.tool == "WebFetch" }.count
            let searches = count - pages
            var parts: [String] = []
            if pages > 0 { parts.append(pages == 1 ? String(localized: "opened a page") : String(localized: "opened \(pages) pages")) }
            if searches > 0 { parts.append(String(localized: "searched the web")) }
            return parts.joined(separator: ", ")
        case .agent:
            return count == 1 ? String(localized: "started an agent") : String(localized: "started \(count) agents")
        case .other:
            let names = Set(calls.map(\.tool))
            if names.count == 1, let name = names.first { return pastTense(name) ?? String(localized: "called \(displayName(tool: name))") }
            return String(localized: "called \(names.count) tools")
        }
    }

    /// The question the decision card asks: `Run the command?`.
    static func question(tool: String) -> String {
        switch tool {
        case "Bash": String(localized: "Run the command?")
        case "KillShell": String(localized: "Stop the command?")
        case "Edit", "MultiEdit", "NotebookEdit": String(localized: "Edit the file?")
        case "Write": String(localized: "Write the file?")
        case "Read", "NotebookRead": String(localized: "Read the file?")
        case "Grep", "Glob": String(localized: "Search the code?")
        case "WebFetch": String(localized: "Open the page?")
        case "WebSearch": String(localized: "Search the web?")
        case "Task", "Agent": String(localized: "Start an agent?")
        case "ExitPlanMode": String(localized: "Proceed with the plan?")
        case "AskUserQuestion": String(localized: "Answer the question?")
        default: String(localized: "Call \(displayName(tool: tool))?")
        }
    }

    /// What the deny-with-a-note card is titled: `Deny Command`.
    static func denial(tool: String) -> String {
        switch kind(of: tool) {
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
