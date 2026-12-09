@testable import AeonCore
import Foundation
import Testing

/// The chat the timeline gives is the one the apps drew from Claude Code's transcripts before it:
/// line by line, the frozen parser of then (`LegacyTranscriptParser`, `LegacyMeaning`) and the
/// Mac's records of the same lines come to the same things said, steps, results and notices.
///
/// The fixture's records are the daemon's (`records_of_the_fixture_session` in
/// `daemon/src/agents/claude.rs` writes them). With `AEON_PARITY_DIR`, the same comparison runs on
/// every `<name>.entries.jsonl` there and its `<name>.records.jsonl`, the lines of real sessions
/// as an older Mac and this one send them (`parity_corpus` in the same file writes them), and
/// what differs goes into `differences.txt` there.
struct TimelineParityTests {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    @Test func theFixtureSessionReadsAsItDidBefore() throws {
        let lines = try String(contentsOf: Self.fixtures.appendingPathComponent("claude-session.jsonl"), encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        let records = try JSONDecoder().decode([TimelineRecord].self,
                                               from: Data(contentsOf: Self.fixtures.appendingPathComponent("claude-session.records.json")))
        #expect(lines.count == records.count)
        var parity = Parity()
        for (line, record) in zip(lines, records) {
            parity.compare(entry: Data(line.utf8), record: record)
        }
        #expect(parity.differences == [])
        // The fixture has every kind of thing to compare.
        #expect(parity.seenKinds.isSuperset(of: ["user", "text", "thinking", "call", "hidden", "result", "notice", "taskEnded"]))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AEON_PARITY_DIR"] != nil))
    func realSessionsReadAsTheyDidBefore() throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AEON_PARITY_DIR"]))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".entries.jsonl") }
        var differences: [String] = []
        var compared = 0
        for name in names.sorted() {
            let session = String(name.dropLast(".entries.jsonl".count))
            let entries = try Data(contentsOf: dir.appendingPathComponent(name)).split(separator: UInt8(ascii: "\n"))
            let frames = try Data(contentsOf: dir.appendingPathComponent("\(session).records.jsonl")).split(separator: UInt8(ascii: "\n"))
            guard entries.count == frames.count else {
                differences.append("\(session): \(entries.count) entries, \(frames.count) records")
                continue
            }
            var parity = Parity()
            for (entry, frame) in zip(entries, frames) {
                parity.compare(entry: Data(entry), record: try JSONDecoder().decode(TimelineRecord.self, from: Data(frame)))
            }
            compared += entries.count
            differences += parity.differences.map { "\(session) \($0)" }
        }
        print("compared \(compared) lines of \(names.count) sessions")
        try differences.joined(separator: "\n").write(to: dir.appendingPathComponent("differences.txt"), atomically: true, encoding: .utf8)
        #expect(differences == [])
    }
}

/// What the chat takes from one line, in terms both readings give.
private enum Seen: Equatable {
    case user(String, pictures: [Int])
    case text(String)
    case thinking(String)
    /// A call the chat doesn't show, and the task list and next-step box after it.
    case hidden(id: String, plan: [PlanItem], nextStep: NextStepSeen?)
    case call(CallSeen)
    case result(id: String, isError: Bool, output: String, hunks: [Hunk]?, pictures: [Int], inBackground: Bool, answers: [QuestionAnswer]?)
    case notice(String)
    case taskEnded(id: String, state: String, exitCode: Int?)

    var kind: String {
        switch self {
        case .user: "user"
        case .text: "text"
        case .thinking: "thinking"
        case .hidden: "hidden"
        case .call: "call"
        case .result: "result"
        case .notice: "notice"
        case .taskEnded: "taskEnded"
        }
    }
}

private struct NextStepSeen: Equatable {
    let recap: String
    let question: String
    let replies: [String]
}

private struct CallSeen: Equatable {
    let id: String
    let name: String
    let step: StepKind
    let activity: ToolActivity
    let ask: ToolAsk
    let deed: ToolDeed?
    let flags: [Bool]
    let line: CallLine
    let description: String?
    let edits: CallEdits?
    let background: BackgroundWork?
    let todo: [PlanItem]?
    let questions: [Question]?
    let plan: String?
}

/// Both readings of a session, line by line: what each gives, and where they differ.
private struct Parity {
    private(set) var differences: [String] = []
    private(set) var seenKinds: Set<String> = []
    private var old = Reading()
    private var new = Reading()
    /// The calls that gave the person files. The old reading took one for a step like any other,
    /// without its pictures; the timeline gives it as a message of its own, with them. Neither
    /// the call nor its result has a reading of before to be held to.
    private var givenFiles: Set<String> = []

    /// What a reading keeps from line to line.
    struct Reading {
        var cwd: String?
        var branch: String?
        var contextTokens: Int?
        var compactedFrom: Int??
        var plan: [PlanItem] = []
        /// Each call's questions, for its result's answers.
        var questions: [String: [Question]] = [:]
        var legacyQuestions: [String: [JSONValue]] = [:]
    }

    mutating func compare(entry data: Data, record: TimelineRecord) {
        let entry = (try? JSONValue(json: data)) ?? .null
        let before = seenKinds
        let legacy = legacyLine(entry).filter { !gaveFiles($0) }
        let timeline = recordLine(record).filter { !gaveFiles($0) }
        if legacy != timeline {
            // Only what differs: whole lines may hold long outputs.
            let differing = (0..<max(legacy.count, timeline.count)).filter { legacy[safe: $0] != timeline[safe: $0] }
            let pairs = differing.map { "\(String(describing: legacy[safe: $0])) ≠ \(String(describing: timeline[safe: $0]))" }
            differences.append("line \(record.line): \(pairs.joined(separator: "; "))")
        }
        let date = Self.date(of: entry)
        if !legacy.isEmpty, date != record.time {
            differences.append("line \(record.line): time \(String(describing: date)) ≠ \(String(describing: record.time))")
        }
        if (old.cwd, old.branch, old.contextTokens) != (new.cwd, new.branch, new.contextTokens) || old.compactedFrom != new.compactedFrom {
            differences.append("line \(record.line): meta \((old.cwd, old.branch, old.contextTokens, old.compactedFrom)) ≠ \((new.cwd, new.branch, new.contextTokens, new.compactedFrom))")
        }
        seenKinds = before.union(legacy.map(\.kind))
    }

    private static func date(of entry: JSONValue) -> Date? {
        entry["timestamp"]?.string.flatMap(TimelineRecord.date)
    }

    /// A call that gave the person files, or its result.
    private func gaveFiles(_ seen: Seen) -> Bool {
        switch seen {
        case .call(let call): givenFiles.contains(call.id)
        case .result(let id, _, _, _, _, _, _): givenFiles.contains(id)
        default: false
        }
    }

    // MARK: Before

    private mutating func legacyLine(_ entry: JSONValue) -> [Seen] {
        if old.cwd == nil { old.cwd = entry["cwd"]?.string }
        if let branch = entry["gitBranch"]?.string { old.branch = branch }
        if entry["isSidechain"]?.bool != true {
            switch entry["type"]?.string {
            case "assistant":
                if let usage = entry["message"]?["usage"] {
                    let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { usage[$0]?.number }.reduce(0, +)
                    if tokens > 0 { old.contextTokens = Int(tokens) }
                }
            case "system" where entry["subtype"]?.string == "compact_boundary":
                old.contextTokens = nil
                old.compactedFrom = .some(entry["compactMetadata"]?["preTokens"]?.number.map { Int($0) })
            default:
                break
            }
        }
        // The old reading took a turn the desktop app continued by itself for the person's words;
        // the timeline leaves it out.
        if entry["turnOrigin"]?.string == "auto_continuation" {
            return []
        }
        return LegacyTranscriptParser.pieces(of: entry).map { legacySeen($0) }
    }

    private mutating func legacySeen(_ piece: LegacyPiece) -> Seen {
        switch piece {
        case .userText(let text, let pictures):
            return .user(text, pictures: pictures.map(\.index))
        case .assistantText(let text):
            return .text(text)
        case .thinking(let text):
            return .thinking(text)
        case .toolUse(let id, let name, let input) where LegacyMeaning.isHidden(name):
            var nextStep: NextStepSeen?
            if name == "mcp__ccd_turn__update_plan" {
                old.plan = LegacyMeaning.plan(old.plan, updatedWith: input)
            } else if name == "mcp__ccd_turn__wrap_up" {
                old.plan = old.plan.map { $0.with(.done) }
                nextStep = LegacyMeaning.nextStep(input).map { NextStepSeen(recap: $0.recap, question: $0.question, replies: $0.replies) }
            }
            return .hidden(id: id, plan: old.plan, nextStep: nextStep)
        case .toolUse(let id, let name, let input):
            if name == "SendUserFile" { givenFiles.insert(id) }
            if name == "AskUserQuestion" { old.legacyQuestions[id] = input["questions"]?.array }
            let todo = name == "TodoWrite" ? LegacyMeaning.plan(of: input) : nil
            if let todo { old.plan = todo }
            return .call(CallSeen(
                id: id, name: LegacyMeaning.displayName(tool: name), step: LegacyMeaning.step(name), activity: LegacyMeaning.activity(name),
                ask: LegacyMeaning.ask(name), deed: LegacyMeaning.deed(name),
                flags: [name == "Bash", name == "Write", name == "WebFetch", name == "Task" || name == "Agent", name == "TodoWrite",
                        name == "ExitPlanMode" || name == "AskUserQuestion"],
                line: LegacyMeaning.line(tool: name, input: input, cwd: old.cwd), description: LegacyMeaning.description(tool: name, input: input),
                edits: LegacyMeaning.edits(tool: name, input: input), background: LegacyMeaning.backgroundWork(tool: name, input: input),
                todo: todo, questions: name == "AskUserQuestion" ? LegacyMeaning.questions(input) : nil,
                plan: name == "ExitPlanMode" ? input["plan"]?.string ?? "" : nil
            ))
        case .toolResult(let id, let isError, let output, let hunks, let pictures):
            let questions = old.legacyQuestions[id]
            // The old reading took an option's preview for part of its answer; the timeline gives
            // the answer alone.
            let answers = !isError ? questions.map {
                LegacyMeaning.answers(questions: $0, output: output).map { answer in
                    QuestionAnswer(question: answer.question,
                                   answer: answer.answer.map { $0.components(separatedBy: "\" selected preview:")[0] })
                }
            } : nil
            return .result(id: id, isError: isError, output: output, hunks: hunks, pictures: pictures.map(\.index),
                           inBackground: LegacyMeaning.startedInBackground(output), answers: answers)
        case .notice(let text):
            return .notice(text)
        case .taskEnded(let id, let status, let exitCode):
            let state = switch status {
            case "failed", "error": "failed"
            case "killed", "stopped", "cancelled", "canceled": "stopped"
            default: exitCode.map { $0 == 0 ? "done" : "failed" } ?? "done"
            }
            return .taskEnded(id: id, state: state, exitCode: exitCode)
        }
    }

    // MARK: Now

    private mutating func recordLine(_ record: TimelineRecord) -> [Seen] {
        if new.cwd == nil { new.cwd = record.meta.cwd }
        if let branch = record.meta.branch { new.branch = branch }
        if let tokens = record.meta.contextTokens { new.contextTokens = tokens }
        if let compaction = record.meta.compacted {
            new.contextTokens = nil
            new.compactedFrom = .some(compaction.preTokens)
        }
        return record.items.compactMap { seen($0) }
    }

    private mutating func seen(_ item: TimelineItem) -> Seen? {
        switch item {
        case .user(let text, let pictures):
            return .user(text, pictures: pictures.map(\.index))
        case .text(let text):
            return .text(text)
        case .turnError(_, let text):
            return text.isEmpty ? nil : .text(text)
        case .thinking(let text):
            return .thinking(text)
        case .call(let id, let tool) where tool.isHidden:
            var nextStep: NextStepSeen?
            switch tool.kind {
            case .progress(let update):
                new.plan = update.applied(to: new.plan)
            case .nextStep(let recap, let ask, let replies):
                new.plan = new.plan.map { $0.with(.done) }
                nextStep = ask.map { NextStepSeen(recap: recap, question: $0, replies: replies) }
            default:
                break
            }
            return .hidden(id: id, plan: new.plan, nextStep: nextStep)
        case .call(let id, let tool):
            let traits = ToolTraits(tool)
            var todo: [PlanItem]?
            var questions: [Question]?
            var plan: String?
            var edits: CallEdits?
            switch tool.kind {
            case .todo(let items):
                todo = items
                new.plan = items
            case .question(let asked):
                questions = asked
                new.questions[id] = asked
            case .plan(let text): plan = text
            case .edit(let replacements?): edits = .replacements(replacements)
            case .write(let content): edits = .newFile(content)
            default: break
            }
            return .call(CallSeen(
                id: id, name: traits.name, step: traits.step, activity: traits.activity, ask: traits.ask, deed: traits.deed,
                flags: [traits.isCommand, traits.isWrite, traits.isFetch, traits.isAgent, traits.isTodo, traits.standsAlone],
                line: tool.line(cwd: new.cwd), description: tool.commandDescription, edits: edits, background: tool.backgroundWork,
                todo: todo, questions: questions, plan: plan
            ))
        case .result(let result):
            let answers = !result.isError ? new.questions[result.call].map { QuestionAnswer.answers(to: $0, from: result.answers) } : nil
            // Foundation's parser, which the old reading went through, drops a byte order mark
            // that starts a text; it shows nothing either way.
            let output = result.output.hasPrefix("\u{FEFF}") ? String(result.output.dropFirst()) : result.output
            return .result(id: result.call, isError: result.isError, output: output, hunks: result.hunks, pictures: result.pictures.map(\.index),
                           inBackground: result.inBackground, answers: answers)
        case .notice(let notice):
            return .notice(Self.words(notice))
        case .taskEnded(let call, let status, let exitCode):
            let state = switch status {
            case .failed: "failed"
            case .stopped: "stopped"
            case .finished: exitCode.map { $0 == 0 ? "done" : "failed" } ?? "done"
            }
            return .taskEnded(id: call, state: state, exitCode: exitCode)
        // Claude's records end no turn: another agent's do.
        case .turnEnded, .unknown:
            return nil
        }
    }

    /// A notice as the apps word it, in English.
    private static func words(_ notice: TimelineNotice) -> String {
        switch notice {
        case .interrupted: "Interrupted"
        case .compacted: "Context compacted"
        case .commandOutput(let text): text
        case .task(let name, .failed): name.map { "Background task “\($0)” failed" } ?? "Background task failed"
        case .task(let name, .stopped): name.map { "Background task “\($0)” stopped" } ?? "Background task stopped"
        case .task(let name, .finished): name.map { "Background task “\($0)” finished" } ?? "Background task finished"
        case .report(let from): from.map { "Report from agent “\($0)”" } ?? "Message from another session"
        case .unknown: ""
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
