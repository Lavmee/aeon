import CCRemoteCore
import ForeskoChatSDK
import Foundation

/// A session's transcript as chat messages, built line by line. A value: a long history is built
/// off the main thread and handed over whole, and the chat gets one update for a batch of lines
/// rather than one for each.
///
/// The chat takes an append-only history whose messages change in place, so everything is
/// appended in arrival order, and later news (a tool's result, a prompt's answer) rewrites a
/// message where it is. The tool calls between two things said are one message, a `StepGroup`.
struct TranscriptState: Sendable {
    private(set) var messages: [ChatMessage] = []
    /// The message each tool call is in: its group's.
    private(set) var toolMessageIndex: [String: Int] = [:]
    private(set) var toolInputs: [String: JSONValue] = [:]
    private(set) var toolOutputs: [String: String] = [:]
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
    /// The plan Claude last wrote with TodoWrite.
    private(set) var plan: [PlanItem] = []
    /// The lines the session's edits added and removed, together.
    private(set) var diffTotal = DiffStat(added: 0, removed: 0)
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

    /// The messages of `lines`, with a row offering earlier ones first when the session has more.
    static func build(_ lines: [TranscriptLine], firstLine: UInt64? = nil, expandsSteps: Bool = false) -> TranscriptState {
        var state = TranscriptState()
        state.expandsSteps = expandsSteps
        let start = firstLine ?? lines.first?.line
        if let start, start > 0 {
            state.messages.append(.custom(id: EarlierMessages.id, .incoming, EarlierMessages(state: .idle)))
        }
        state.firstLine = start
        for line in lines {
            state.apply(line: line.line, entry: line.entry)
        }
        return state
    }

    /// Whether lines before the first shown are on the Mac.
    var hasEarlier: Bool { (firstLine ?? 0) > 0 }

    /// What Claude is doing, while a call runs: `Правит LocalStore.swift`.
    var currentToolText: String? {
        guard let currentToolId, let call = call(currentToolId), call.state == .running else { return nil }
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
            case .userText(let text):
                openGroupIndex = nil
                if let pending = pendingOutgoing.firstIndex(where: { $0.text == text }) {
                    // Our own message reached Claude: mark it rather than show a second copy.
                    setUserState(.delivered, at: pendingOutgoing.remove(at: pending).index)
                } else {
                    messages.append(.custom(id: id, .outgoing, UserMessage(text: text, state: .delivered), date: date))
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
            case .toolUse(let toolUseId, let name, let input):
                toolInputs[toolUseId] = input
                toolStarted[toolUseId] = date
                let diff = DiffStat(tool: name, input: input)
                let call = ToolCall(
                    toolUseId: toolUseId, tool: name, summary: ToolSummary.text(tool: name, input: input, cwd: cwd),
                    state: .running, diff: diff
                )
                if let diff {
                    diffTotal = DiffStat(added: diffTotal.added + diff.added, removed: diffTotal.removed + diff.removed)
                }
                if name == "TodoWrite" {
                    plan = Self.plan(of: input)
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
            case .toolResult(let toolUseId, let isError, let output, let hunks):
                replyStarted = false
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
            case .notice(let text):
                openGroupIndex = nil
                messages.append(.custom(id: id, .incoming, Notice(text: text), date: date))
                awaitingClaude = false
                replyStarted = false
            }
        }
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

    mutating func setUserState(_ state: UserMessage.State, at index: Int) {
        guard messages.indices.contains(index), var message = messages[index].custom?.value(as: UserMessage.self) else { return }
        message.state = state
        messages[index].custom = ChatCustomContent(message)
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

    private static func preview(_ output: String) -> String? {
        let line = output.prefix(400).split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        guard let line, !line.isEmpty else { return nil }
        return String(line.prefix(120))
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
