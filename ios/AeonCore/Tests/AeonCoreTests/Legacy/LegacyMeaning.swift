@testable import AeonCore
import Foundation

// What the apps made of Claude Code's tool calls before the timeline, frozen as it was (their
// `ToolSummary`, `DiffStat` and `TranscriptState`), in the terms the timeline's are now given:
// the oracle of `TimelineParityTests`.

/// What one transcript line gave the chat.
enum LegacyPiece: Equatable {
    case userText(String, pictures: [PicturePlace] = [])
    case assistantText(String)
    case thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case toolResult(toolUseId: String, isError: Bool, output: String, hunks: [Hunk]? = nil, pictures: [PicturePlace] = [])
    case notice(String)
    case taskEnded(toolUseId: String, status: String, exitCode: Int?)
}

/// What an edit's call says it changes.
enum CallEdits: Equatable {
    case replacements([TextEdit])
    case newFile(String)
}

enum LegacyMeaning {
    private static let preferredKeys = [
        "command", "file_path", "notebook_path", "path", "pattern", "url", "query",
        "description", "prompt", "skill", "subagent_type",
    ]

    static func line(tool: String, input: JSONValue, cwd: String?) -> CallLine {
        switch tool {
        case "Bash":
            if let command = input["command"]?.string {
                return .text(withoutCd(command.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? command))
            }
        case "TaskStop", "TaskOutput", "KillShell", "BashOutput":
            return .text("")
        case "Artifact":
            let what = input["path"]?.string ?? input["title"]?.string ?? input["file_path"]?.string.map { URL(fileURLWithPath: $0).lastPathComponent }
            return .text(what ?? "")
        default:
            break
        }
        if tool == "Task" || tool == "Agent" {
            return .text([input["subagent_type"]?.string, input["description"]?.string].compactMap { $0 }.joined(separator: " · "))
        }
        for key in preferredKeys {
            if let value = input[key]?.string, !value.isEmpty {
                let line = value.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? value
                return .text(key.hasSuffix("path") ? PathFormatting.relative(line, to: cwd) : line)
            }
        }
        if tool == "TodoWrite", let todos = input["todos"]?.array {
            return .tasks(todos.count)
        }
        for key in ["title", "name", "action", "id"] {
            if let value = input[key]?.string, !value.isEmpty, !value.contains("\n") {
                return .text(String(value.prefix(120)))
            }
        }
        return .text("")
    }

    static func description(tool: String, input: JSONValue) -> String? {
        guard tool == "Bash", let text = input["description"]?.string else { return nil }
        let line = text.split(separator: "\n", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : String(line.prefix(160))
    }

    static func isHidden(_ tool: String) -> Bool {
        tool.hasPrefix("mcp__ccd_turn__") || tool == "ToolSearch"
    }

    static func withoutCd(_ command: String) -> String {
        guard let match = command.firstMatch(of: /^\s*cd\s+("[^"]*"|'[^']*'|\S+)\s*(&&|;)\s*/) else { return command }
        let rest = String(command[match.range.upperBound...])
        return rest.isEmpty ? command : withoutCd(rest)
    }

    static func displayName(tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        let parts = tool.dropFirst(5).components(separatedBy: "__")
        guard parts.count >= 2 else { return String(tool.dropFirst(5)) }
        return "\(parts[0]) · \(parts.dropFirst().joined(separator: "__"))"
    }

    static func step(_ tool: String) -> StepKind {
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

    static func activity(_ tool: String) -> ToolActivity {
        switch tool {
        case "Bash": .runningCommand
        case "BashOutput": .checkingCommandOutput
        case "KillShell": .stoppingCommand
        case "Read", "NotebookRead": .reading
        case "Edit", "MultiEdit", "NotebookEdit": .editing
        case "Write": .writing
        case "Grep", "Glob": .searchingCode
        case "WebFetch": .openingPage
        case "WebSearch": .searchingWeb
        case "Task", "Agent": .agentWorking
        case "TodoWrite": .makingPlan
        case "TaskStop": .stoppingTask
        case "TaskOutput": .checkingTaskOutput
        case "Artifact": .openingArtifact
        case "ExitPlanMode": .proposingPlan
        case "AskUserQuestion": .askingQuestion
        default: .calling
        }
    }

    static func deed(_ tool: String) -> ToolDeed? {
        switch tool {
        case "TaskStop", "KillShell": .stoppedTask
        case "TaskOutput", "BashOutput": .checkedTaskOutput
        case "Skill": .openedSkill
        case "Artifact": .openedArtifact
        case "SendMessage": .messagedAgent
        default: nil
        }
    }

    static func ask(_ tool: String) -> ToolAsk {
        switch tool {
        case "Bash": .runCommand
        case "KillShell": .stopCommand
        case "Edit", "MultiEdit", "NotebookEdit": .editFile
        case "Write": .writeFile
        case "Read", "NotebookRead": .readFile
        case "Grep", "Glob": .searchCode
        case "WebFetch": .openPage
        case "WebSearch": .searchWeb
        case "Task", "Agent": .startAgent
        case "ExitPlanMode": .proceedWithPlan
        case "AskUserQuestion": .answerQuestion
        default: .call
        }
    }

    static func edits(tool: String, input: JSONValue) -> CallEdits? {
        let replacement = { (item: JSONValue) in TextEdit(old: item["old_string"]?.string ?? "", new: item["new_string"]?.string ?? "") }
        switch tool {
        case "Edit": return .replacements([replacement(input)])
        case "MultiEdit": return .replacements((input["edits"]?.array ?? []).map(replacement))
        case "Write": return .newFile(input["content"]?.string ?? "")
        default: return nil
        }
    }

    /// An edit's result's `structuredPatch`, as the apps numbered it.
    static func hunks(patch: JSONValue) -> [Hunk]? {
        guard let items = patch.array else { return nil }
        return items.compactMap { item in
            guard let oldStart = item["oldStart"]?.number.map(Int.init), let newStart = item["newStart"]?.number.map(Int.init),
                  let texts = item["lines"]?.array?.compactMap(\.string)
            else { return nil }
            var old = oldStart
            var new = newStart
            for text in texts {
                switch text.first {
                case "-": old += 1
                case "+": new += 1
                case "\\": continue
                default:
                    old += 1
                    new += 1
                }
            }
            return Hunk(oldStart: oldStart, oldCount: item["oldLines"]?.number.map(Int.init) ?? old - oldStart,
                        newStart: newStart, newCount: item["newLines"]?.number.map(Int.init) ?? new - newStart, lines: texts)
        }
    }

    static func backgroundWork(tool: String, input: JSONValue) -> BackgroundWork? {
        let flag = input["run_in_background"]
        let inBackground = flag?.bool == true || flag?.string == "true"
        let trimmed = input["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = trimmed?.isEmpty == false ? trimmed : nil
        switch tool {
        case "Bash" where inBackground:
            let command = input["command"]?.string ?? ""
            return BackgroundWork(kind: .command, title: description ?? command, detail: description == nil ? nil : command, inBackground: true)
        case "Task", "Agent":
            return BackgroundWork(kind: .agent, title: description, detail: input["subagent_type"]?.string, inBackground: inBackground)
        default:
            return nil
        }
    }

    static func startedInBackground(_ output: String) -> Bool {
        output.hasPrefix("Async agent launched") || output.hasPrefix("Command running in background")
    }

    static func plan(_ plan: [PlanItem], updatedWith input: JSONValue) -> [PlanItem] {
        if let items = input["items"]?.array {
            return items.compactMap { item in
                guard let text = item["content"]?.string else { return nil }
                return PlanItem(text: text, activeText: text, status: status(item["status"]?.string))
            }
        }
        var plan = plan
        if input["advance"]?.bool == true {
            let current = plan.firstIndex { $0.status == .inProgress }
            if let current { plan[current] = plan[current].with(.done) }
            let from = current.map { $0 + 1 } ?? 0
            if from < plan.count, let next = plan[from...].firstIndex(where: { $0.status == .pending }) {
                plan[next] = plan[next].with(.inProgress)
            }
        }
        for number in input["done"]?.array ?? [] {
            if let index = number.number.map({ Int($0) - 1 }), plan.indices.contains(index) {
                plan[index] = plan[index].with(.done)
            }
        }
        if let index = input["start"]?.number.map({ Int($0) - 1 }), plan.indices.contains(index) {
            plan[index] = plan[index].with(.inProgress)
        }
        return plan
    }

    static func plan(of input: JSONValue) -> [PlanItem] {
        (input["todos"]?.array ?? []).compactMap { todo in
            guard let text = todo["content"]?.string else { return nil }
            return PlanItem(text: text, activeText: todo["activeForm"]?.string ?? text, status: status(todo["status"]?.string))
        }
    }

    private static func status(_ text: String?) -> PlanItem.Status {
        switch text {
        case "completed": .done
        case "in_progress": .inProgress
        default: .pending
        }
    }

    /// The next-step box: what it did, the question and the replies; none without a question.
    static func nextStep(_ input: JSONValue) -> (recap: String, question: String, replies: [String])? {
        guard let question = input["ask"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty
        else { return nil }
        let replies = (input["actions"]?.array ?? []).compactMap { action -> String? in
            guard action["action"]?.string == nil,
                  let label = action["label"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty
            else { return nil }
            return label
        }
        return (input["recap"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", question, replies)
    }

    static func questions(_ input: JSONValue) -> [Question] {
        (input["questions"]?.array ?? []).compactMap { item in
            guard let text = item["question"]?.string else { return nil }
            let options = (item["options"]?.array ?? []).compactMap { option -> Question.Option? in
                guard let label = option["label"]?.string else { return nil }
                return Question.Option(label: label, description: option["description"]?.string)
            }
            return Question(question: text, header: item["header"]?.string, options: options, isMulti: item["multiSelect"]?.bool == true)
        }
    }

    static func answers(questions: [JSONValue], output: String) -> [QuestionAnswer] {
        questions.compactMap { item in
            guard let question = item["question"]?.string else { return nil }
            guard let start = output.range(of: "\"\(question)\"=\"") else { return QuestionAnswer(question: question, answer: nil) }
            let rest = output[start.upperBound...]
            let ends = ["\", \"", "\". ", "\"\n"].compactMap { rest.range(of: $0)?.lowerBound }
            let end = ends.min() ?? (rest.hasSuffix("\"") ? rest.index(before: rest.endIndex) : rest.endIndex)
            let answer = String(rest[..<end])
            return QuestionAnswer(question: question, answer: answer.isEmpty || answer == "[No preference]" ? nil : answer)
        }
    }
}
