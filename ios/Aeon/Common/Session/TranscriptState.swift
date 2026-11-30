import AeonChat
import AeonCore
import Foundation

/// A session's transcript as chat messages, built line by line. A value: a long history is built
/// off the main thread and handed over whole, and the chat gets one update for a batch of lines
/// rather than one for each.
///
/// The chat takes an append-only history whose messages change in place, so everything is
/// appended in arrival order, and later news (a tool's result, a prompt's answer) rewrites a
/// message where it is. Your message, shown as you send it, alone moves: when its line comes, it
/// goes after what came in before it. The tool calls between two things said are one message, a
/// `StepGroup`.
struct TranscriptState: Sendable {
    private(set) var messages: [ChatMessage] = []
    /// The message each tool call is in: its group's.
    private(set) var toolMessageIndex: [String: Int] = [:]
    private(set) var toolInputs: [String: JSONValue] = [:]
    private(set) var toolOutputs: [String: String] = [:]
    /// The pictures of each tool's result: a screenshot, a picture it read.
    private(set) var toolPictures: [String: [LinePicture]] = [:]
    /// What each edit changed, numbered, as its result tells it.
    private(set) var toolHunks: [String: [FileEdit.Hunk]] = [:]
    /// When each call started and ended, as the transcript dates them.
    private(set) var toolStarted: [String: Date] = [:]
    private(set) var toolFinished: [String: Date] = [:]
    /// The session's folder on the Mac; tool paths are shown relative to it.
    private(set) var cwd: String?
    private(set) var gitBranch: String?
    /// When the transcript last said something, and whether Claude owed a reply then: together
    /// they tell that Claude works on the Mac in a run this phone didn't start.
    private(set) var lastEntryDate: Date?
    private(set) var awaitingClaude = false
    /// Claude has begun its reply to the last thing it was told (your message, a tool's result):
    /// until then it thinks, or is about to write.
    private(set) var replyStarted = false
    /// One of Claude's last few replies began with thinking: it thinks before it answers in this
    /// session. The last alone would say no after a short word that followed a step.
    private(set) var thinksFirst = false
    /// How Claude's last few replies began: with thinking or not.
    private var replyStarts: [Bool] = []
    /// The tool call Claude is in the middle of, for the status line.
    private(set) var currentToolId: String?
    /// Claude's questions with no answer in the transcript yet, by tool use id.
    private(set) var openQuestions: [String] = []
    /// Agents whose calls have no result yet: Claude waits for them together.
    private var runningAgents: Set<String> = []
    /// The plan Claude last wrote with TodoWrite, or its task list in the desktop app.
    private(set) var plan: [PlanItem] = []
    /// The question Claude's last turn ended with in the desktop app's next-step box, until
    /// something is said in the session.
    private(set) var nextStep: NextStep?
    /// What Claude set going beside the chat: commands left running, agents. In the order started.
    private(set) var background: [BackgroundTask] = []
    /// The lines the session's edits added and removed, together.
    private(set) var diffTotal = DiffStat(added: 0, removed: 0)
    /// How full the context window is: what Claude's last answer was given, from its usage. None
    /// before the first answer, and again after a compaction until Claude answers.
    private(set) var contextTokens: Int?
    /// The transcript told how full the context is, or was compacted: the panel shows it.
    private(set) var knowsContext = false
    /// The most the conversation was ever given, before compactions too: past 200 thousand it runs
    /// with a million-token window, which the transcript doesn't name.
    private(set) var mostContextTokens = 0
    /// The line of the last compaction, which ends one the phone asked for.
    private(set) var lastCompaction: UInt64?
    /// The transcript lines in it: `firstLine..<nextLine`.
    private(set) var firstLine: UInt64?
    private(set) var nextLine: UInt64?
    /// Messages shown when sent, waiting for their line in the transcript.
    var pendingOutgoing: [(index: Int, text: String)] = []
    /// New groups of steps open, as the detailed view has them.
    var expandsSteps = false
    /// The group the next tool call joins: the last message, while nothing was said after it.
    private var openGroupIndex: Int?

    /// As much of a tool's output as its details show.
    static let maxOutput = 20_000

    /// The messages of `lines`, with a row offering earlier ones first when the session has more,
    /// and the ends of the phone's turns among them, each after its turn's last line. An end whose
    /// turn ended before the first line, or after the last, isn't shown.
    static func build(_ lines: [TranscriptLine], firstLine: UInt64? = nil, expandsSteps: Bool = false,
                      turnEnds: [TurnEnd] = []) -> TranscriptState {
        var state = TranscriptState()
        state.expandsSteps = expandsSteps
        let start = firstLine ?? lines.first?.line
        if let start, start > 0 {
            state.messages.append(.custom(id: EarlierMessages.id, .incoming, EarlierMessages(state: .idle)))
        }
        state.firstLine = start
        // In the order they came where several ends share a line.
        let ends = turnEnds.enumerated()
            .filter { $0.element.line > (start ?? 0) }
            .sorted { ($0.element.line, $0.offset) < ($1.element.line, $1.offset) }
            .map(\.element)
        var nextEnd = 0
        for line in lines {
            while nextEnd < ends.count, ends[nextEnd].line <= line.line {
                state.append(ends[nextEnd])
                nextEnd += 1
            }
            state.apply(line: line.line, entry: line.entry)
        }
        while nextEnd < ends.count, ends[nextEnd].line <= (state.nextLine ?? 0) {
            state.append(ends[nextEnd])
            nextEnd += 1
        }
        return state
    }

    /// Claude's answers say what they were given: the uncached, cache-written and cache-read input
    /// together fill the window. A compaction empties it until the next answer.
    private mutating func noteContext(_ entry: JSONValue, line: UInt64) {
        guard entry["isSidechain"]?.bool != true else { return }
        switch entry["type"]?.string {
        case "assistant":
            guard let usage = entry["message"]?["usage"] else { return }
            let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                .compactMap { usage[$0]?.number }
                .reduce(0, +)
            // An error or a reply Claude Code wrote itself was given nothing.
            guard tokens > 0 else { return }
            contextTokens = Int(tokens)
            knowsContext = true
            mostContextTokens = max(mostContextTokens, Int(tokens))
        case "system" where entry["subtype"]?.string == "compact_boundary":
            contextTokens = nil
            knowsContext = true
            lastCompaction = line
            if let before = entry["compactMetadata"]?["preTokens"]?.number {
                mostContextTokens = max(mostContextTokens, Int(before))
            }
        default:
            break
        }
    }

    /// Whether lines before the first shown are on the Mac.
    var hasEarlier: Bool { (firstLine ?? 0) > 0 }

    /// What Claude is doing, while a call runs: `Editing LocalStore.swift`; agents it set going
    /// together all at once, `3 agents are working`.
    var currentToolText: String? {
        guard let currentToolId, let call = call(currentToolId), call.state == .running else { return nil }
        if ToolSummary.isAgent(call.tool), runningAgents.count > 1 {
            let count = runningAgents.count
            return String(localized: "\(count) agents are working")
        }
        return ToolSummary.activity(call)
    }

    func call(_ toolUseId: String) -> ToolCall? {
        guard let index = toolMessageIndex[toolUseId] else { return nil }
        return messages[index].custom?.value(as: StepGroup.self)?.calls.first { $0.toolUseId == toolUseId }
    }

    mutating func apply(line: UInt64, entry: JSONValue) {
        if firstLine == nil { firstLine = line }
        nextLine = line + 1
        if cwd == nil {
            cwd = entry["cwd"]?.string
        }
        if let branch = entry["gitBranch"]?.string, branch != gitBranch {
            gitBranch = branch
        }
        noteContext(entry, line: line)
        let date = TranscriptParser.date(of: entry)
        let pieces = TranscriptParser.pieces(of: entry)
        // A thought took from the line before it to its own: lines are dated as they end.
        let previousDate = lastEntryDate
        if !pieces.isEmpty, let date {
            lastEntryDate = date
        }
        for (offset, piece) in pieces.enumerated() {
            let id = "\(line).\(offset)"
            switch piece {
            case .userText(let text, let pictures):
                openGroupIndex = nil
                // Said: the box's question is answered, by a button of its or otherwise.
                nextStep = nil
                if let pending = pendingOutgoing.firstIndex(where: { $0.text == text }) {
                    // Our own message reached Claude: mark it rather than show a second copy.
                    let index = pendingOutgoing.remove(at: pending).index
                    setUserState(.delivered, at: index)
                    settle(at: index)
                } else {
                    let pictures = pictures.map { LinePicture(line: line, place: $0) }
                    messages.append(.custom(id: id, .outgoing, UserMessage(text: text, state: .delivered, pictures: pictures), date: date))
                }
                awaitingClaude = true
                replyStarted = false
            case .assistantText(let text):
                openGroupIndex = nil
                messages.append(ChatMessage(id: id, .incoming, text, date: date))
                awaitingClaude = false
                startReply(thinking: false)
            case .thinking(let text):
                let seconds = date.flatMap { date in
                    previousDate.map { Int(date.timeIntervalSince($0).rounded()) }
                }.flatMap { (0...3600).contains($0) ? $0 : nil }
                think(text, seconds: seconds, id: id, date: date)
                awaitingClaude = true
                startReply(thinking: true)
            case .toolUse(let toolUseId, let name, let input) where ToolSummary.isHidden(name):
                // The desktop app's own task list and next-step box: the plan and the card over the
                // field, not steps.
                if name == ToolSummary.taskListTool {
                    plan = Self.plan(plan, updatedWith: input)
                } else if name == ToolSummary.wrapUpTool {
                    plan = plan.map { $0.with(.done) }
                    nextStep = NextStep(id: toolUseId, input: input)
                }
                awaitingClaude = true
                startReply(thinking: false)
            case .toolUse(let toolUseId, let name, let input):
                toolInputs[toolUseId] = input
                if let task = Self.backgroundTask(id: toolUseId, tool: name, input: input, date: date) {
                    background.append(task)
                }
                toolStarted[toolUseId] = date
                if ToolSummary.isAgent(name) {
                    runningAgents.insert(toolUseId)
                }
                let diff = DiffStat(tool: name, input: input)
                let call = ToolCall(
                    toolUseId: toolUseId, tool: name, summary: ToolSummary.text(tool: name, input: input, cwd: cwd),
                    description: ToolSummary.description(tool: name, input: input), state: .running, diff: diff
                )
                if let diff {
                    diffTotal = DiffStat(added: diffTotal.added + diff.added, removed: diffTotal.removed + diff.removed)
                }
                if name == "TodoWrite" {
                    plan = Self.plan(of: input)
                }
                if name == "AskUserQuestion" {
                    openQuestions.append(toolUseId)
                }
                // A plan to approve and questions to answer stand in the chat on their own.
                let alone = StepGroup.standsAlone(name)
                if !alone, let open = openGroupIndex, open == messages.count - 1,
                   var group = messages[open].custom?.value(as: StepGroup.self) {
                    group.calls.append(call)
                    messages[open].custom = ChatCustomContent(group)
                    toolMessageIndex[toolUseId] = open
                } else {
                    toolMessageIndex[toolUseId] = messages.count
                    openGroupIndex = alone ? nil : messages.count
                    messages.append(.custom(id: id, .incoming, StepGroup(calls: [call], isExpanded: expandsSteps), date: date))
                }
                currentToolId = toolUseId
                awaitingClaude = true
                startReply(thinking: false)
            case .toolResult(let toolUseId, let isError, let output, let hunks, let pictures):
                if !pictures.isEmpty {
                    toolPictures[toolUseId] = pictures.map { LinePicture(line: line, place: $0) }
                }
                replyStarted = false
                runningAgents.remove(toolUseId)
                openQuestions.removeAll { $0 == toolUseId }
                if let task = background.firstIndex(where: { $0.id == toolUseId }) {
                    // One left in the background answers at once that it started; it ends later.
                    if Self.startedInBackground(output) {
                        background[task].inBackground = true
                    } else if isError {
                        background[task].state = .failed
                        background[task].ended = date
                    } else if !background[task].inBackground {
                        background[task].state = .done
                        background[task].ended = date
                    }
                }
                toolOutputs[toolUseId] = output.count > Self.maxOutput ? String(output.suffix(Self.maxOutput)) : output
                toolFinished[toolUseId] = date
                if !isError, var hunks, let edited = call(toolUseId), edited.diff != nil {
                    // A file the edit made has no hunks in the result: all of it, from line 1.
                    if hunks.isEmpty, edited.tool == "Write" {
                        hunks = [FileEdit.newFile(toolInputs[toolUseId]?["content"]?.string ?? "")]
                    }
                    if !hunks.isEmpty {
                        toolHunks[toolUseId] = hunks
                        // What the edit did to the file, rather than what it was given: a Write over a
                        // file adds only the lines that differ.
                        let diff = DiffStat(hunks)
                        if let before = edited.diff, before != diff {
                            diffTotal = DiffStat(added: diffTotal.added - before.added + diff.added,
                                                 removed: diffTotal.removed - before.removed + diff.removed)
                            updateCall(toolUseId) { $0.diff = diff }
                        }
                    }
                }
                let questions = toolInputs[toolUseId]?["questions"]?.array
                updateCall(toolUseId) { call in
                    call.state = isError ? .failed : .done
                    call.resultPreview = Self.preview(output)
                    if call.tool == "AskUserQuestion", !isError, let questions {
                        call.answers = QuestionAnswer.parse(questions: questions, output: output)
                    }
                }
                // A failed edit changed nothing.
                if isError, let diff = call(toolUseId)?.diff {
                    diffTotal = DiffStat(added: diffTotal.added - diff.added, removed: diffTotal.removed - diff.removed)
                }
            case .taskEnded(let toolUseId, let status, let exitCode):
                if let task = background.firstIndex(where: { $0.id == toolUseId }) {
                    background[task].state = switch status {
                    case "failed", "error": .failed
                    case "killed", "stopped", "cancelled", "canceled": .stopped
                    default: exitCode.map { $0 == 0 ? .done : .failed } ?? .done
                    }
                    background[task].ended = date
                    background[task].exitCode = exitCode
                }
            case .notice(let text):
                openGroupIndex = nil
                messages.append(.custom(id: id, .incoming, Notice(text: text), date: date))
                awaitingClaude = false
                replyStarted = false
            }
        }
    }

    /// Puts your message at `index`, whose line has just come, after what came in while it waited
    /// for it: the transcript has all of that before it, as the session opened anew would show it.
    /// That is the rest of a turn a message sent during it waited for, or what Claude Code records
    /// as it resumes a session before taking the message. Your messages after this one, which
    /// haven't reached Claude yet, stay after it.
    private mutating func settle(at index: Int) {
        let later = (index + 1)..<messages.count
        let yours = later.filter { Self.isYoursUndelivered(messages[$0]) }
        let earlier = later.filter { !Self.isYoursUndelivered(messages[$0]) }
        guard !earlier.isEmpty else { return }
        reorder(Array(0..<index) + earlier + [index] + yours)
    }

    /// Puts the messages in `order`, given as where each was: the calls and messages kept by place
    /// follow them.
    private mutating func reorder(_ order: [Int]) {
        var moved = Array(messages.indices)
        for (new, old) in order.enumerated() {
            moved[old] = new
        }
        messages = order.map { messages[$0] }
        toolMessageIndex = toolMessageIndex.mapValues { moved[$0] }
        openGroupIndex = openGroupIndex.map { moved[$0] }
        pendingOutgoing = pendingOutgoing.map { (index: moved[$0.index], text: $0.text) }
    }

    /// The messages as the chat shows them: yours on their way to Claude come last, where they
    /// will be once it has them, rather than where you wrote them while it worked.
    var shownMessages: [ChatMessage] {
        guard let first = messages.firstIndex(where: Self.isOnItsWay) else { return messages }
        let rest = messages[first...]
        guard rest.contains(where: { !Self.isOnItsWay($0) }) else { return messages }
        return Array(messages[..<first]) + rest.filter { !Self.isOnItsWay($0) } + rest.filter(Self.isOnItsWay)
    }

    /// A message of yours that goes to Claude when it can: being sent, kept for when the Mac is
    /// back, waiting for the turn, or given to Claude and not yet in its transcript.
    private static func isOnItsWay(_ message: ChatMessage) -> Bool {
        guard let state = message.custom?.value(as: UserMessage.self)?.state else { return false }
        return [.sending, .queued, .waiting, .sent].contains(state)
    }

    /// A message of yours the transcript doesn't have yet: one being sent, waiting, kept for when
    /// the Mac is back, or one that didn't go.
    private static func isYoursUndelivered(_ message: ChatMessage) -> Bool {
        guard let user = message.custom?.value(as: UserMessage.self) else { return false }
        return user.state != .delivered
    }

    /// A reply's first piece tells whether Claude thinks first; the pieces after it tell nothing.
    private mutating func startReply(thinking: Bool) {
        if !replyStarted {
            replyStarts = Array((replyStarts + [thinking]).suffix(5))
            thinksFirst = replyStarts.contains(true)
        }
        replyStarted = true
    }

    /// Puts a thought among the steps, where it came, or on a row of its own when nothing is
    /// open. Thinking that goes on without a step between is the same thought.
    private mutating func think(_ text: String, seconds: Int?, id: String, date: Date?) {
        if let open = openGroupIndex, open == messages.count - 1, var group = messages[open].custom?.value(as: StepGroup.self) {
            let position = group.calls.count
            if let last = group.thoughts.indices.last, group.thoughts[last].position == position {
                let earlier = group.thoughts[last]
                group.thoughts[last].text = [earlier.text, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
                group.thoughts[last].seconds = earlier.seconds.map { $0 + (seconds ?? 0) } ?? seconds
            } else {
                group.thoughts.append(Thought(id: id, text: text, seconds: seconds, position: position, isOpen: expandsSteps))
            }
            messages[open].custom = ChatCustomContent(group)
        } else {
            // The steps that follow join it, as they would join a group.
            openGroupIndex = messages.count
            let thought = Thought(id: id, text: text, seconds: seconds, position: 0, isOpen: expandsSteps)
            messages.append(.custom(id: id, .incoming, StepGroup(calls: [], thoughts: [thought], isExpanded: expandsSteps), date: date))
        }
    }

    /// Opens or closes a thought on its row.
    mutating func toggleThought(_ thoughtID: String, at index: Int) {
        guard messages.indices.contains(index), var group = messages[index].custom?.value(as: StepGroup.self),
              let position = group.thoughts.firstIndex(where: { $0.id == thoughtID })
        else { return }
        group.thoughts[position].isOpen.toggle()
        messages[index].custom = ChatCustomContent(group)
    }

    /// Adds a message of the phone's own (one sent, a prompt's card, a run's summary).
    @discardableResult
    mutating func append(_ message: ChatMessage) -> Int {
        openGroupIndex = nil
        messages.append(message)
        return messages.count - 1
    }

    /// The end of a turn of the phone's run, under what the chat has.
    mutating func append(_ end: TurnEnd) {
        append(.custom(id: end.id, .incoming, end.summary))
    }

    mutating func update(at index: Int, _ change: (inout ChatMessage) -> Void) {
        guard messages.indices.contains(index) else { return }
        change(&messages[index])
    }

    /// Changes a tool call where it is, in its group.
    mutating func updateCall(_ toolUseId: String, _ change: (inout ToolCall) -> Void) {
        guard let index = toolMessageIndex[toolUseId],
              var group = messages[index].custom?.value(as: StepGroup.self),
              let position = group.calls.firstIndex(where: { $0.toolUseId == toolUseId })
        else { return }
        change(&group.calls[position])
        messages[index].custom = ChatCustomContent(group)
    }

    /// Opens or closes a group of steps.
    mutating func setExpanded(_ expanded: Bool, at index: Int) {
        guard messages.indices.contains(index), var group = messages[index].custom?.value(as: StepGroup.self),
              group.isExpanded != expanded
        else { return }
        group.isExpanded = expanded
        messages[index].custom = ChatCustomContent(group)
    }

    /// Every group of steps open, or closed, for the detailed view or the usual one, and their
    /// thoughts with them.
    mutating func setAllExpanded(_ expanded: Bool) {
        expandsSteps = expanded
        for index in messages.indices {
            setExpanded(expanded, at: index)
            guard var group = messages[index].custom?.value(as: StepGroup.self),
                  group.thoughts.contains(where: { $0.isOpen != expanded })
            else { continue }
            for thought in group.thoughts.indices { group.thoughts[thought].isOpen = expanded }
            messages[index].custom = ChatCustomContent(group)
        }
    }

    /// Other words for one of your messages that waits for the turn.
    mutating func setUserText(_ text: String, at index: Int) {
        guard messages.indices.contains(index), let message = messages[index].custom?.value(as: UserMessage.self) else { return }
        messages[index].custom = ChatCustomContent(UserMessage(text: text, state: message.state, pictures: message.pictures))
    }

    mutating func setUserState(_ state: UserMessage.State, at index: Int) {
        guard messages.indices.contains(index), var message = messages[index].custom?.value(as: UserMessage.self) else { return }
        let wasOnItsWay = Self.isOnItsWay(messages[index])
        message.state = state
        messages[index].custom = ChatCustomContent(message)
        if wasOnItsWay, state == .withdrawn || state == .failed {
            // It won't go: it stays where the chat showed it, and what comes later goes under it.
            let others = messages.indices.filter { $0 != index }
            reorder(others.filter { !Self.isOnItsWay(messages[$0]) } + [index] + others.filter { Self.isOnItsWay(messages[$0]) })
        }
    }

    mutating func setEarlier(_ state: EarlierMessages.State) {
        guard messages.first?.id == EarlierMessages.id else { return }
        messages[0].custom = ChatCustomContent(EarlierMessages(state: state))
    }

    /// The files the edits since `index` changed, and their lines together: what a turn changed.
    func changes(since index: Int) -> TurnChanges? {
        var files: [String] = []
        var added = 0
        var removed = 0
        for message in messages[max(0, index)...] {
            guard let group = message.custom?.value(as: StepGroup.self) else { continue }
            for call in group.calls where call.state == .done {
                guard let diff = call.diff else { continue }
                added += diff.added
                removed += diff.removed
                if !files.contains(call.summary) { files.append(call.summary) }
            }
        }
        guard !files.isEmpty else { return nil }
        return TurnChanges(files: files, diff: DiffStat(added: added, removed: removed))
    }

    /// Every edit of the session that went through, in order, for the changes screen.
    var edits: [FileEdit] {
        messages.flatMap { message -> [FileEdit] in
            guard let group = message.custom?.value(as: StepGroup.self) else { return [] }
            return group.calls.compactMap { call in
                guard call.state == .done, call.diff != nil, let input = toolInputs[call.toolUseId],
                      let hunks = toolHunks[call.toolUseId] ?? FileEdit.hunks(tool: call.tool, input: input)
                else { return nil }
                return FileEdit(toolUseId: call.toolUseId, path: call.summary, hunks: hunks)
            }
        }
    }

    /// The first line of a result worth reading: a JSON answer's message, past markers such as
    /// `<artifact-content-authored-by-others/>` and a cut output's `[… earlier output omitted]`.
    private static func preview(_ output: String) -> String? {
        let head = output.prefix(2000)
        if head.hasPrefix("{"), let data = String(head).data(using: .utf8),
           let json = try? JSONDecoder().decode(JSONValue.self, from: data),
           let message = json["message"]?.string ?? json["result"]?.string ?? json["text"]?.string {
            return preview(message)
        }
        let line = head.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { line in
                !line.isEmpty && !line.hasPrefix("[…") && !(line.hasPrefix("<") && line.hasSuffix(">") && !line.contains(" "))
            }
        return line.map { String($0.prefix(120)) }
    }

    /// What a call started that goes on beside the chat: a command left in the background, an
    /// agent; `nil` for every other call.
    private static func backgroundTask(id: String, tool: String, input: JSONValue, date: Date?) -> BackgroundTask? {
        // The transcript may keep it as text: `"run_in_background": "true"`.
        let flag = input["run_in_background"]
        let inBackground = flag?.bool == true || flag?.string == "true"
        let trimmed = input["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = trimmed?.isEmpty == false ? trimmed : nil
        switch tool {
        case "Bash" where inBackground:
            let command = input["command"]?.string ?? ""
            return BackgroundTask(id: id, kind: .command, title: description ?? command, detail: description == nil ? nil : command,
                                  inBackground: true, state: .running, started: date)
        case "Task", "Agent":
            return BackgroundTask(id: id, kind: .agent, title: description ?? String(localized: "Agent"), detail: input["subagent_type"]?.string,
                                  inBackground: inBackground, state: .running, started: date)
        default:
            return nil
        }
    }

    /// A call's answer that its work goes on in the background, to end with a notification.
    private static func startedInBackground(_ output: String) -> Bool {
        output.hasPrefix("Async agent launched") || output.hasPrefix("Command running in background")
    }

    /// The desktop app's task list after a call of its tool: a whole new list, or the next item
    /// started, or items marked done and one started, by their numbers from 1.
    private static func plan(_ plan: [PlanItem], updatedWith input: JSONValue) -> [PlanItem] {
        if let items = input["items"]?.array {
            return items.compactMap { item in
                guard let text = item["content"]?.string else { return nil }
                let status: PlanItem.Status = switch item["status"]?.string {
                case "completed": .done
                case "in_progress": .inProgress
                default: .pending
                }
                return PlanItem(text: text, activeText: text, status: status)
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

    private static func plan(of input: JSONValue) -> [PlanItem] {
        (input["todos"]?.array ?? []).compactMap { todo in
            guard let text = todo["content"]?.string else { return nil }
            let status: PlanItem.Status = switch todo["status"]?.string {
            case "completed": .done
            case "in_progress": .inProgress
            default: .pending
            }
            return PlanItem(text: text, activeText: todo["activeForm"]?.string ?? text, status: status)
        }
    }
}

/// The row at the top of a session whose earlier messages are still on the Mac.
struct EarlierMessages: Hashable, Sendable {
    static let id = "earlier"

    enum State: Hashable, Sendable {
        case idle
        case loading
        case failed
    }

    let state: State
}
