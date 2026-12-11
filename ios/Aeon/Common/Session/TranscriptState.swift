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
    /// Each call's tool in full: what its sheet, its card and the changes screen show.
    private(set) var tools: [String: Tool] = [:]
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
    /// The to-do list Claude last wrote, or its task list in the desktop app.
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
            state.apply(line.record)
        }
        while nextEnd < ends.count, ends[nextEnd].line <= (state.nextLine ?? 0) {
            state.append(ends[nextEnd])
            nextEnd += 1
        }
        return state
    }

    /// How full the context window is, as a record tells it: what Claude's answer was given, or
    /// a compaction, which empties it until the next answer.
    private mutating func noteContext(_ meta: RecordMeta, line: UInt64) {
        if let tokens = meta.contextTokens {
            contextTokens = tokens
            knowsContext = true
            mostContextTokens = max(mostContextTokens, tokens)
        }
        if let compaction = meta.compacted {
            contextTokens = nil
            knowsContext = true
            lastCompaction = line
            if let before = compaction.preTokens {
                mostContextTokens = max(mostContextTokens, before)
            }
        }
    }

    /// Whether lines before the first shown are on the Mac.
    var hasEarlier: Bool { (firstLine ?? 0) > 0 }

    /// What Claude is doing, while a call runs: `Editing LocalStore.swift`; agents it set going
    /// together all at once, `3 agents are working`.
    var currentToolText: String? {
        guard let currentToolId, let call = call(currentToolId), call.state == .running else { return nil }
        if call.tool.isAgent, runningAgents.count > 1 {
            let count = runningAgents.count
            return String(localized: "\(count) agents are working")
        }
        return ToolSummary.activity(call)
    }

    func call(_ toolUseId: String) -> ToolCall? {
        guard let index = toolMessageIndex[toolUseId] else { return nil }
        return messages[index].custom?.value(as: StepGroup.self)?.calls.first { $0.toolUseId == toolUseId }
    }

    mutating func apply(_ record: TimelineRecord) {
        let line = record.line
        if firstLine == nil { firstLine = line }
        nextLine = line + 1
        if cwd == nil {
            cwd = record.meta.cwd
        }
        if let branch = record.meta.branch, branch != gitBranch {
            gitBranch = branch
        }
        noteContext(record.meta, line: line)
        let date = record.time
        // What a newer Mac sends that this app doesn't know shows nothing.
        let items = record.items.filter(\.isKnown)
        // A thought took from the line before it to its own: lines are dated as they end.
        let previousDate = lastEntryDate
        if !items.isEmpty, let date {
            lastEntryDate = date
        }
        for (offset, item) in items.enumerated() {
            let id = "\(line).\(offset)"
            switch item {
            case .user(let text, let pictures):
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
            case .text(let text), .turnError(_, let text):
                openGroupIndex = nil
                messages.append(ChatMessage(id: id, .incoming, text, date: date))
                awaitingClaude = false
                startReply(thinking: false)
            case .thinking(let text) where !text.isEmpty:
                // Claude's words as it thinks read as the rest of what it says: they are often its
                // only account of what it is about to do. It still owes its reply.
                openGroupIndex = nil
                messages.append(.custom(id: id, .incoming, ThoughtText(text: text), date: date))
                awaitingClaude = true
                startReply(thinking: true)
            case .thinking:
                let seconds = date.flatMap { date in
                    previousDate.map { Int(date.timeIntervalSince($0).rounded()) }
                }.flatMap { (0...3600).contains($0) ? $0 : nil }
                think(seconds: seconds, id: id, date: date)
                awaitingClaude = true
                startReply(thinking: true)
            case .call(let callId, let tool) where tool.isHidden:
                // The desktop app's own task list and next-step box: the plan and the card over the
                // field, not steps.
                switch tool.kind {
                case .progress(let update):
                    plan = update.applied(to: plan)
                case .nextStep(let recap, let ask, let replies):
                    plan = plan.map { $0.with(.done) }
                    nextStep = NextStep(id: callId, recap: recap, question: ask, replies: replies)
                default:
                    break
                }
                awaitingClaude = true
                startReply(thinking: false)
            case .call(let callId, let tool):
                apply(call: callId, tool: tool, id: id, date: date)
            case .result(let result):
                apply(result, line: line, date: date)
            case .taskEnded(let callId, let status, let exitCode):
                if let task = background.firstIndex(where: { $0.id == callId }) {
                    background[task].state = switch status {
                    case .failed: .failed
                    case .stopped: .stopped
                    case .finished: exitCode.map { $0 == 0 ? .done : .failed } ?? .done
                    }
                    background[task].ended = date
                    background[task].exitCode = exitCode
                }
            case .notice(let notice):
                openGroupIndex = nil
                let row = Notice(text: Self.words(notice))
                // Claude Code tells some things again and again at once (a task that notifies a
                // score of times): the same line twice in a row says nothing more.
                if messages.last?.custom?.value(as: Notice.self) == row { break }
                messages.append(.custom(id: id, .incoming, row, date: date))
                awaitingClaude = false
                replyStarted = false
            case .turnEnded(let durationMs):
                // A turn its agent timed itself (DeepSeek Harness): done, in how long, and what its
                // edits changed. Claude Code's transcript has no such line; this phone's own runs
                // tell their ends apart (`TurnEnd`).
                openGroupIndex = nil
                let start = messages.lastIndex { $0.direction == .outgoing } ?? 0
                var summary = TurnSummary(outcome: .done, duration: .milliseconds(Int64(clamping: durationMs)), steps: nil, costUSD: nil)
                summary.changes = changes(since: start)
                messages.append(.custom(id: id, .incoming, summary, date: date))
                awaitingClaude = false
                replyStarted = false
            case .unknown:
                break
            }
        }
    }

    private mutating func apply(call callId: String, tool: Tool, id: String, date: Date?) {
        tools[callId] = tool
        let traits = ToolTraits(tool)
        if let work = tool.backgroundWork {
            background.append(BackgroundTask(id: callId, kind: work.kind, title: work.title ?? String(localized: "Agent"),
                                             detail: work.detail, inBackground: work.inBackground, state: .running, started: date))
        }
        toolStarted[callId] = date
        if traits.isAgent {
            runningAgents.insert(callId)
        }
        let diff = DiffStat(tool)
        let call = ToolCall(toolUseId: callId, tool: traits, summary: ToolSummary.text(tool, cwd: cwd),
                            description: tool.commandDescription, state: .running, diff: diff)
        if let diff {
            diffTotal = DiffStat(added: diffTotal.added + diff.added, removed: diffTotal.removed + diff.removed)
        }
        switch tool.kind {
        case .todo(let items): plan = items
        case .question: openQuestions.append(callId)
        default: break
        }
        // A plan to approve, questions to answer and files given stand in the chat on their own.
        if !traits.standsAlone, let open = openGroupIndex, open == messages.count - 1,
           var group = messages[open].custom?.value(as: StepGroup.self) {
            group.calls.append(call)
            messages[open].custom = ChatCustomContent(group)
            toolMessageIndex[callId] = open
        } else {
            toolMessageIndex[callId] = messages.count
            openGroupIndex = traits.standsAlone ? nil : messages.count
            messages.append(.custom(id: id, .incoming, StepGroup(calls: [call], isExpanded: expandsSteps), date: date))
        }
        currentToolId = callId
        awaitingClaude = true
        startReply(thinking: false)
    }

    private mutating func apply(_ result: CallResult, line: UInt64, date: Date?) {
        let callId = result.call
        if !result.pictures.isEmpty {
            toolPictures[callId] = result.pictures.map { LinePicture(line: line, place: $0) }
        }
        replyStarted = false
        runningAgents.remove(callId)
        openQuestions.removeAll { $0 == callId }
        if let task = background.firstIndex(where: { $0.id == callId }) {
            // One left in the background answers at once that it started; it ends later.
            if result.inBackground {
                background[task].inBackground = true
            } else if result.isError {
                background[task].state = .failed
                background[task].ended = date
            } else if !background[task].inBackground {
                background[task].state = .done
                background[task].ended = date
            }
        }
        let output = result.output
        toolOutputs[callId] = output.count > Self.maxOutput ? String(output.suffix(Self.maxOutput)) : output
        toolFinished[callId] = date
        if !result.isError, let given = result.hunks, let edited = call(callId), edited.diff != nil {
            var hunks = FileEdit.hunks(given)
            // A file the edit made has no hunks in the result: all of it, from line 1.
            if hunks.isEmpty, case .write(let content) = tools[callId]?.kind {
                hunks = [FileEdit.newFile(content)]
            }
            if !hunks.isEmpty {
                toolHunks[callId] = hunks
                // What the edit did to the file, rather than what it was given: a Write over a
                // file adds only the lines that differ.
                let diff = DiffStat(hunks)
                if let before = edited.diff, before != diff {
                    diffTotal = DiffStat(added: diffTotal.added - before.added + diff.added,
                                         removed: diffTotal.removed - before.removed + diff.removed)
                    updateCall(callId) { $0.diff = diff }
                }
            }
        }
        let questions = tools[callId]?.questions ?? []
        var given: GivenFiles?
        if !result.isError, case .files(let caption, let paths) = tools[callId]?.kind {
            let words = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pictures = result.pictures.map { LinePicture(line: line, place: $0) }
            // A result that doesn't tell what it gave: the files as the call named them.
            let told = !pictures.isEmpty || !result.files.isEmpty
            given = GivenFiles(caption: words?.isEmpty == false ? words : nil, pictures: pictures, files: told ? result.files : paths)
        }
        updateCall(callId) { call in
            call.state = result.isError ? .failed : .done
            call.resultPreview = Self.preview(output)
            if call.tool.lone == .questions, !result.isError {
                call.answers = QuestionAnswer.answers(to: questions, from: result.answers)
            }
            call.given = given
        }
        // A failed edit changed nothing.
        if result.isError, let diff = call(callId)?.diff {
            diffTotal = DiffStat(added: diffTotal.added - diff.added, removed: diffTotal.removed - diff.removed)
        }
    }

    /// A notice as the chat words it.
    private static func words(_ notice: TimelineNotice) -> String {
        switch notice {
        case .interrupted: String(localized: "Interrupted")
        case .compacted: String(localized: "Context compacted")
        case .commandOutput(let text): text
        case .task(let name, .failed): name.map { String(localized: "Background task “\($0)” failed") } ?? String(localized: "Background task failed")
        case .task(let name, .stopped): name.map { String(localized: "Background task “\($0)” stopped") } ?? String(localized: "Background task stopped")
        case .task(let name, .finished): name.map { String(localized: "Background task “\($0)” finished") } ?? String(localized: "Background task finished")
        case .report(let from): from.map { String(localized: "Report from agent “\($0)”") } ?? String(localized: "Message from another session")
        case .unknown: ""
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
    /// back, waiting for the turn or for the tool calls running, or given to Claude and not yet in
    /// its transcript.
    private static func isOnItsWay(_ message: ChatMessage) -> Bool {
        guard let state = message.custom?.value(as: UserMessage.self)?.state else { return false }
        return [.sending, .queued, .waiting, .steering, .sent].contains(state)
    }

    /// A message of yours whose line the transcript is yet to have, to be marked when it comes
    /// rather than shown twice: being sent, or held on the Mac.
    static func awaitsItsLine(_ state: UserMessage.State) -> Bool {
        [.sending, .waiting, .steering].contains(state)
    }

    /// The transcript has your message with these words from this moment on: one the Mac still
    /// held when Claude had already read it.
    func hasDelivered(_ text: String, since date: Date) -> Bool {
        messages.reversed().contains { message in
            guard let user = message.custom?.value(as: UserMessage.self), user.state == .delivered, user.text == text,
                  let delivered = message.date
            else { return false }
            // Both times are the Mac's; a second for the transcript writing its line as a block ends.
            return delivered >= date.addingTimeInterval(-1)
        }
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

    /// Puts a thought without words among the steps, where it came, or on a row of its own when
    /// nothing is open. Thinking that goes on without a step between is the same thought.
    private mutating func think(seconds: Int?, id: String, date: Date?) {
        if let open = openGroupIndex, open == messages.count - 1, var group = messages[open].custom?.value(as: StepGroup.self) {
            let position = group.calls.count
            if let last = group.thoughts.indices.last, group.thoughts[last].position == position {
                let earlier = group.thoughts[last].seconds
                group.thoughts[last].seconds = earlier.map { $0 + (seconds ?? 0) } ?? seconds
            } else {
                group.thoughts.append(Thought(id: id, seconds: seconds, position: position))
            }
            messages[open].custom = ChatCustomContent(group)
        } else {
            // The steps that follow join it, as they would join a group.
            openGroupIndex = messages.count
            let thought = Thought(id: id, seconds: seconds, position: 0)
            messages.append(.custom(id: id, .incoming, StepGroup(calls: [], thoughts: [thought], isExpanded: expandsSteps), date: date))
        }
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

    /// Every group of steps open, or closed, for the detailed view or the usual one.
    mutating func setAllExpanded(_ expanded: Bool) {
        expandsSteps = expanded
        for index in messages.indices {
            setExpanded(expanded, at: index)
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

    /// Recorded thought texts in the chat, in display order.
    var thoughtTextEntries: [(id: String, thought: ThoughtText)] {
        messages.compactMap { message in
            guard let thought = message.custom?.value(as: ThoughtText.self) else { return nil }
            return (message.id, thought)
        }
    }

    /// Stores an on-device translation on a thought row, updating its custom value only when changed.
    mutating func setThoughtTranslation(_ translation: String?, showsOriginal: Bool? = nil, at index: Int) {
        guard messages.indices.contains(index), var thought = messages[index].custom?.value(as: ThoughtText.self) else { return }
        let nextOriginal = translation == nil ? false : (showsOriginal ?? thought.showsOriginal)
        guard thought.translation != translation || thought.showsOriginal != nextOriginal else { return }
        thought.translation = translation
        thought.showsOriginal = nextOriginal
        messages[index].custom = ChatCustomContent(thought)
    }

    /// Toggles a thought row between its translation and its original text, returning the new state.
    @discardableResult
    mutating func toggleThoughtOriginal(at index: Int) -> Bool? {
        guard messages.indices.contains(index), var thought = messages[index].custom?.value(as: ThoughtText.self) else { return nil }
        thought.showsOriginal.toggle()
        messages[index].custom = ChatCustomContent(thought)
        return thought.showsOriginal
    }

    /// Clears translations from every thought row when thought translation is turned off.
    mutating func clearThoughtTranslations() {
        for index in messages.indices {
            setThoughtTranslation(nil, at: index)
        }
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
                guard call.state == .done, call.diff != nil, let tool = tools[call.toolUseId],
                      let hunks = toolHunks[call.toolUseId] ?? FileEdit.hunks(of: tool)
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

private extension TimelineItem {
    /// Something this app shows: not a kind of item, or of notice, that a newer Mac sends.
    var isKnown: Bool {
        switch self {
        case .unknown, .notice(.unknown): false
        // An error Claude Code gave no words: nothing to show.
        case .turnError(_, let text): !text.isEmpty
        default: true
        }
    }
}
