import AeonChat
import AeonCore
import Foundation
import Observation

/// One session's chat: what the phone kept of its transcript, shown at once, then the transcript
/// followed live from the Mac, plus the run this phone started and the permission prompts it
/// raised. Messages written while the Mac is away wait in a queue and go when it is back.
///
/// A session open in Claude on the Mac (the desktop app, a terminal) is worked in through the
/// aeon mod there instead: messages, Stop and permission answers go to that Claude, and no run
/// of the phone's own is started.
///
/// What the composer and the session list read is kept apart from the messages, so that a line
/// arriving redraws the chat and nothing else.
@Observable
@MainActor
final class SessionModel {
    /// Where a permission request is shown.
    private enum PromptRef: Hashable {
        /// On its tool call, in a group of steps.
        case tool(String)
        /// Over the field only, by its request id: a subagent's, whose call isn't in the chat.
        case loose(String)
    }

    enum Phase: Equatable {
        case idle
        /// Waiting for the Mac to start Claude.
        case starting
        case working
    }

    let hostId: String
    let sessionId: String
    /// The Mac or server the session is on, for what the chat says of it.
    var pairedHost: PairedHost?
    var hostName: String { pairedHost?.name ?? "Mac" }
    /// "Mac", or the server's name: see `PairedHost.word`.
    var hostWord: String { pairedHost?.word ?? "Mac" }
    private(set) var transcript = TranscriptState()
    private(set) var isLoaded = false
    private(set) var phase = Phase.idle
    private(set) var streamError: String?
    var runError: String?
    /// The agent's id (`SessionInfo.agent`); none for the Mac's first, Claude Code.
    private(set) var agent: String?
    /// The agent with its modes, once the Mac has listed them.
    var agentInfo: AgentInfo? { AgentCatalog.shared.agent(agent, hostId: hostId) }
    /// What the texts call the agent.
    var agentName: String { AgentCatalog.shared.name(agent, hostId: hostId) }
    /// What tags call the agent: its product.
    var agentProduct: String { AgentCatalog.shared.product(agent, hostId: hostId) }
    /// The agent isn't Claude Code, which the daemon serves itself: it has a host of its own, which
    /// keeps the session's model and mode.
    var isHostedAgent: Bool { AgentCatalog.shared.isHosted(agent, hostId: hostId) }
    /// Only a private Desktop's permission hook can hand a request back to Codex.
    /// It opens the Mac dialog after the phone passes, so the two never appear together.
    var canPassToMac: Bool { agent != "codex" || codexQueueOnly }
    var decidesBeside: Bool { isHostedAgent && agent != "codex" }
    /// The link that leaves a decision to the Mac. On the Mac itself that is the agent's window.
    var decideElsewhere: String {
        #if os(macOS)
        if decidesBeside { return String(localized: "Decide in \(agentProduct)") }
        #endif
        return String(localized: "Decide on \(hostWord)")
    }
    /// Where questions left to the Mac are answered.
    var answerElsewhere: String {
        #if os(macOS)
        if decidesBeside { return String(localized: "Answer in \(agentProduct)") }
        #endif
        return String(localized: "Answer on \(hostWord)")
    }
    /// The models the agent's runs start with, which the phone also puts over a Mac session's.
    var models: [ModelOption] { ModelCatalog.shared.models(hostId: hostId, agent: agent) }
    /// The mode this phone's next run in the session starts in: the one picked or a plan went on
    /// in here, otherwise the one last picked anywhere that the agent has.
    var mode: String? {
        get { chosenMode ?? AgentMode.lastPicked(in: agentInfo) }
        set { chosenMode = newValue }
    }
    private var chosenMode: String?
    /// The model, effort and fast mode this phone's next run in the session starts with: the
    /// ones picked here, otherwise the ones last picked anywhere.
    var choice: RunChoice {
        get { chosenChoice ?? .lastPicked }
        set { chosenChoice = newValue }
    }
    private var chosenChoice: RunChoice?
    /// The composer's chip in the window while the card with the model and effort is open over it.
    var runSettingsAnchor: CGRect?
    var selectedTool: ToolDetail?
    /// Bumped when the chat should start over: the session opening (see `showFromEnd`), or its
    /// transcript rewritten on the Mac. Earlier messages go above the others without it: the chat
    /// keeps its place.
    private(set) var historyGeneration = 0
    /// The session is being opened: the first lines it catches up with are history, not news.
    private var isOpening = false

    // What the composer and the list read, kept in step with the transcript.
    private(set) var cwd: String?
    private(set) var gitBranch: String?
    /// The branch the session list gives: another agent's records carry none, and the Mac reads
    /// its folder's.
    private(set) var listedBranch: String?
    /// `aeon · fix/ci`: the folder's name and the branch, when there is one to name.
    var folderAndBranch: String? {
        let folder = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        let branch = (gitBranch ?? listedBranch).flatMap { $0.isEmpty || $0 == "HEAD" ? nil : $0 }
        let parts = [folder, branch].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private(set) var currentToolText: String?
    private(set) var lastEntryDate: Date?
    private(set) var awaitingClaude = false
    /// Claude has begun its reply to the last thing it was told; before that it thinks, or is
    /// about to write.
    private(set) var replyStarted = false
    /// Claude's last reply began with thinking.
    private(set) var thinksFirst = false
    /// Claude thinks now in the run this phone started, by its partial events: since when, and the
    /// latest of its words, a few seconds apart.
    private(set) var liveThoughtSince: Date?
    private(set) var thoughtExcerpt: String?
    private(set) var translatedThoughtExcerpt: String?
    private(set) var showsOriginalLiveThought = false
    /// Permission requests nobody has answered, in the order they came.
    private(set) var openPrompts: [PermissionRequest] = []
    /// The plan Claude last wrote, for the line over the composer.
    private(set) var plan: [PlanItem] = []
    /// The question Claude's last turn ended with in the desktop app's next-step box.
    private(set) var nextStep: NextStep?
    /// The box answered from here or closed: it goes before the transcript says so.
    private var setAsideNextStep: String?
    /// Commands left running and agents, for the session's panel.
    private(set) var background: [BackgroundTask] = []
    /// The lines the session's edits added and removed, for the chip over the chat.
    private(set) var diffTotal = DiffStat(added: 0, removed: 0)
    /// How full the context window is, from the transcript: what Claude's last answer was given.
    private var contextTokens: Int?
    private var knowsContext = false
    private var mostContextTokens = 0
    /// How full the context is, as the Mac's Claude measured it after a turn: the window, and what
    /// fills it.
    private(set) var macContext: ContextUsage?
    /// The system prompt and tools as the transcript last recorded them, which the Mac sizes for
    /// any session: the breakdown where the Mac's Claude didn't measure it.
    private(set) var contextBase: ContextBase?
    /// A compaction this phone asked of the Mac's Claude is under way: since it was asked.
    private var compactAskedAt: Date?
    /// Claude Code compacts the conversation in the run this phone follows, as Claude says: since
    /// when.
    private var runCompactingSince: Date?
    /// The last compaction in the transcript when this phone asked for one: a later one ends it.
    @ObservationIgnored private var compactingAfter: UInt64?
    @ObservationIgnored private var compactingGivesUp: Task<Void, Never>?
    /// Every group of steps open, as the desktop app's detailed view: for every session.
    private(set) var isDetailed = UserDefaults.standard.bool(forKey: SessionModel.detailedKey)
    /// The changes screen is open.
    var showsChanges = false
    /// The plan open in full, over the chat.
    var shownPlan: ShownPlan?
    /// The Mac is being tried again, after "Retry".
    private(set) var isReconnecting = false
    /// The connection was dropped as the app came back from the background, and the phone hasn't
    /// heard from the Mac since: what it knows of Claude is how it was as the app left, maybe
    /// many minutes ago.
    private(set) var isCatchingUp = false
    /// Requests answered while others still waited: the card counts `2 of 3` through them.
    private(set) var answeredInRow = 0
    /// The questions of the Mac's Claude are left to the person at the Mac, as they come.
    var decidesOnMac = false {
        didSet {
            guard decidesOnMac, !oldValue else { return }
            for request in openPrompts where isFromMac(request) {
                passToMac(request)
            }
        }
    }

    @ObservationIgnored let host: RemoteHost
    @ObservationIgnored private let store = LocalStore.shared
    /// Where each permission request is shown: on its tool call, or a card of its own.
    @ObservationIgnored private var promptRefs: [String: PromptRef] = [:]
    /// Permission requests whose tool call has not reached the transcript yet, by tool use id.
    @ObservationIgnored private var requestsAwaitingTool: [String: PermissionRequest] = [:]
    /// Requests whose call is not in the chat, by request id: they are asked over the field alone.
    @ObservationIgnored private var loosePrompts: [String: PermissionPrompt] = [:]
    /// Where in the chat and in which order each request came: they are asked in that order.
    @ObservationIgnored private var arrivals: [String: (position: Int, order: Int)] = [:]
    @ObservationIgnored private var nextArrival = 0
    @ObservationIgnored private var run: RunChannel?
    /// When the run this phone started began, for the elapsed time.
    private(set) var runStartedAt: Date?
    /// Whether the run this phone started thinks before it answers.
    @ObservationIgnored private var runThinks: Bool?
    /// The message the run carries, and whether Claude has started with it: a run the Mac refuses
    /// before that leaves the message not sent.
    @ObservationIgnored private var runMessageID: String?
    @ObservationIgnored private var runReachedClaude = false
    /// Claude's words of the thought under way, as they stream.
    @ObservationIgnored private var liveThought = ""
    @ObservationIgnored private var excerptShownAt = Date.distantPast
    @ObservationIgnored private var pendingThoughtExcerpt: String?
    @ObservationIgnored private var originalThoughtIDs: Set<String> = []
    @ObservationIgnored private var translationTask: Task<Void, Never>?
    @ObservationIgnored private var liveThoughtTranslationTask: Task<Void, Never>?
    /// The run got its `result` and was told no more input is coming.
    @ObservationIgnored private var runIsClosing = false
    /// The connection to the run was lost, usually with the app in the background, and Claude may
    /// still be on it: the phone takes it over again once the Mac is back (`rejoinRun`).
    @ObservationIgnored private var runLost = false
    /// The session list says the Mac runs Claude in the session for a phone: this one before it
    /// was closed, or another.
    @ObservationIgnored private var runsOnHost = false
    @ObservationIgnored private var rejoining: Task<Void, Never>?
    /// A message that waited went to Claude as the turn ended: another turn follows in the run.
    @ObservationIgnored private var turnFollows = false
    /// Stop was pressed in this phone's run during the turn: an error it ends with, and Claude's
    /// exit after it, are the stop's, not failures.
    @ObservationIgnored private var stopAsked = false
    /// Turns' ends that wait for the transcript to reach the line the Mac counted as each ended:
    /// the transcript's stream may bring the turn's last records after the run's `result`.
    @ObservationIgnored private var endsAwaitingLines: [(summary: TurnSummary, line: UInt64)] = []
    /// The ends of the turns the phone ran in the session, kept and shown: the chat built anew
    /// puts them back among the transcript's lines.
    @ObservationIgnored private var turnEnds: [TurnEnd] = []
    /// What Claude left running in the background in this phone's run, in the order it began: the
    /// run goes on after the turn for it, and Claude takes a turn of its own as it ends.
    private(set) var runTasks: [(id: String, title: String)] = []
    /// Set while the session is open in Claude on the Mac, from the subscription.
    private(set) var desktop: DesktopPresence?
    /// The mode picked here for the session on the Mac, until its mod tells the one it runs in.
    var pendingMacMode: String?
    /// The model and effort picked here for the session on the Mac, until its mod tells them.
    var pendingMacChoice: RunChoice?
    /// Sends what the card picked once it rests, rather than at each stop of the slider.
    @ObservationIgnored var overrideSend: Task<Void, Never>?
    /// When the Mac's Claude started its current turn, for the elapsed time.
    private var desktopTurnStartedAt: Date?
    /// Permission requests from the Mac's Claude, answered through the mod rather than a run.
    @ObservationIgnored private var desktopRequests: Set<String> = []
    /// What the Mac's run in this session asks while another client follows it, as the session
    /// list tells it (`adopt`): answered through the Mac without taking the run over.
    @ObservationIgnored private var elsewhereRequests: Set<String> = []
    /// Requests of the Mac's Claude open here that the Mac has yet to repeat since this app
    /// subscribed again: those it doesn't went to its own dialogs meanwhile.
    @ObservationIgnored private var unconfirmed: Set<String> = []
    /// Lines on their way to the local store, written in order by one task.
    @ObservationIgnored private let keeping: AsyncStream<[TranscriptLine]>.Continuation
    /// Whether the queued messages of the last session were put in the chat.
    @ObservationIgnored private var queueShown = false
    /// "Retry" cuts the wait before the next try short.
    @ObservationIgnored private var retriesNow = false
    /// The subscription under way, which `connectionDropped` ends for the next to begin.
    @ObservationIgnored private var subscription: Task<Void, any Error>?
    /// `connectionDropped` ended the subscription: the next begins at once, as nothing failed.
    @ObservationIgnored private var startsOver = false
    /// When the subscription under way caught up.
    @ObservationIgnored private var caughtUpAt: Date?
    /// The backlog of the subscription that began last, until it is shown: one cut short leaves
    /// what it received, and the next asks only for the rest.
    @ObservationIgnored private var unfinished: Backlog?
    /// Whether this app's view of the session watches it: Claude's decisions then come here, not
    /// to its window on the Mac, and no push goes out for it. Nil watches all the while, as the
    /// phone's chat does; a Mac window watches only while it is in front.
    @ObservationIgnored var watches: Bool? {
        didSet {
            if let watches, watches != oldValue { watching?.yield(watches) }
        }
    }
    /// Says `watches` to the subscription open now.
    @ObservationIgnored private var watching: AsyncStream<Bool>.Continuation?
    @ObservationIgnored private var isLoadingEarlier = false

    /// How many of the kept lines a session opens with; earlier ones come with the top row.
    private static let openLines: UInt64 = 1500
    /// How many lines a session asks the Mac for when it has none kept.
    private static let tailLines: UInt64 = 400
    /// How far before the end the kept lines may stop for the rest to come: further back, the
    /// session opens at the end instead, as one with none kept would, and what came between
    /// comes with the top row. The rest shows only once all of it has come, which for a long
    /// day's work through a relay takes minutes.
    private static let catchUpLines: UInt64 = 1000
    /// How many earlier lines the top row brings at a time.
    private static let pageLines: UInt64 = 500

    /// `agent` the session's, where the session list hasn't told it yet: one just started.
    init(hostId: String, sessionId: String, host: RemoteHost, agent: String? = nil) {
        self.hostId = hostId
        self.sessionId = sessionId
        self.host = host
        self.agent = agent
        let (lines, keeping) = AsyncStream<[TranscriptLine]>.makeStream()
        self.keeping = keeping
        let store = store
        Task.detached(priority: .utility) {
            for await batch in lines {
                await store.keep(batch, host: hostId, session: sessionId)
            }
        }
    }

    deinit {
        keeping.finish()
    }

    /// The chat's rows, your messages on their way to Claude last.
    var messages: [ChatMessage] { transcript.shownMessages }

    var unansweredPrompts: Int { openPrompts.count }

    /// The first permission request nobody has answered: pinned over the composer.
    var pendingPrompt: PermissionRequest? { openPrompts.first }

    /// `2 of 3` while several wait: which this one is of those that came together.
    var promptCounter: (index: Int, total: Int)? {
        let total = answeredInRow + openPrompts.count
        return total > 1 && !openPrompts.isEmpty ? (answeredInRow + 1, total) : nil
    }

    /// The requests that only ask to run something: Claude's questions and plans need answers of
    /// their own and are left out of "Allow All".
    var plainPrompts: [PermissionRequest] {
        openPrompts.filter { $0.ask.kind == .permission }
    }

    /// The last request answered here was denied: its card leaves to the side, an allowed one
    /// drops away. Read as the card goes, not drawn from.
    @ObservationIgnored private(set) var deniedLast = false

    /// The Mac is out of reach: the chat shows what was kept, and what is written waits for it.
    var isOffline: Bool { streamError != nil && isLoaded }

    /// The last message of yours that didn't go, for the session's row.
    var unsentText: String? {
        transcript.messages.last { $0.custom?.value(as: UserMessage.self)?.state == .failed }?
            .custom?.value(as: UserMessage.self)?.text
    }

    /// The subagent a request comes from, by what it was sent to do: `Tests`.
    func agent(of request: PermissionRequest) -> String? {
        guard let parent = request.parentCall else { return nil }
        if case .agent(_, let description?, _) = transcript.tools[parent]?.kind { return description }
        return String(localized: "agent")
    }

    var hasQueued: Bool {
        transcript.messages.contains { $0.custom?.value(as: UserMessage.self)?.state == .queued }
    }

    /// Whether a permission request is answered through the mod rather than a run of the phone's.
    func isFromMac(_ request: PermissionRequest) -> Bool {
        desktopRequests.contains(request.requestId)
    }

    /// Whether a request can still be answered here.
    private func isAnswerable(_ request: PermissionRequest) -> Bool {
        run != nil || isFromMac(request)
    }

    /// A Codex thread on another server accepts queued messages between turns too.
    var codexQueueOnly: Bool { agent == "codex" && desktop?.steers == false && desktop?.settings == nil }

    var canSend: Bool { phase != .starting && agentStartingSince == nil }

    /// Since when the agent's app has been opening on the Mac for the session: it was closed, and
    /// the session is its to run.
    private(set) var agentStartingSince: Date?
    /// The agent's app opened for the session a moment ago: the bar over the field says so, then
    /// goes.
    private(set) var agentOpened = false

    /// The agent's app is open and the session caught up: a moment of "open in the background".
    private func agentDidOpen() {
        guard agentStartingSince != nil else { return }
        agentStartingSince = nil
        agentOpened = true
        Task {
            try? await Task.sleep(for: .seconds(4))
            agentOpened = false
        }
    }

    /// When the turn Claude is in started: a run of the phone's, or a turn of the Mac's own Claude.
    var busySince: Date? { runStartedAt ?? desktopTurnStartedAt }

    /// Claude Code compacts the conversation now, since when: on the Mac, as its mod tells; in this
    /// phone's run, as Claude says; or as asked from here, until the Mac says it is done.
    var compactingSince: Date? { desktop?.compactingSince ?? runCompactingSince ?? compactAskedAt }

    var isCompacting: Bool { compactingSince != nil }

    /// Whether the status line has something that changes with time.
    var needsClock: Bool {
        let recent = lastEntryDate.map { Date.now.timeIntervalSince($0) < 90 } ?? false
        return phase != .idle || (awaitingClaude && recent) || streamError != nil || desktop?.busy == true
    }

    /// What the session is doing, for the line over the composer; `nil` while idle.
    func status(now: Date) -> SessionStatus? {
        if streamError != nil, isLoaded {
            return SessionStatus(kind: .offline, text: String(localized: "Can't reach \(hostWord) · reconnecting…"), since: nil)
        }
        if unansweredPrompts > 0 {
            return SessionStatus(kind: .waiting, text: String(localized: "Waiting for your decision"), since: runStartedAt)
        }
        switch phase {
        case .starting:
            return SessionStatus(kind: .starting, text: String(localized: "Starting \(agentName)…"), since: nil)
        case .working:
            return SessionStatus(kind: .working, text: currentToolText ?? String(localized: "\(agentName) is working…"), since: runStartedAt)
        case .idle:
            if run != nil, let task = runTasks.first {
                let text = runTasks.count == 1
                    ? String(localized: "In the background: \(task.title)")
                    : String(localized: "\(runTasks.count) tasks in the background")
                return SessionStatus(kind: .background, text: text, since: nil)
            }
            if desktop?.waitingFor != nil {
                return SessionStatus(kind: .macWaiting, text: String(localized: "Waiting for you on \(hostWord)"), since: desktopTurnStartedAt)
            }
            if desktop?.busy == true {
                return SessionStatus(kind: .macWorking, text: currentToolText ?? String(localized: "\(agentName) is working on \(hostWord)"), since: desktopTurnStartedAt)
            }
            if awaitingClaude, let lastEntryDate, now.timeIntervalSince(lastEntryDate) < 90 {
                return SessionStatus(kind: .macBusy, text: currentToolText ?? String(localized: "\(agentName) is working on \(hostWord)"), since: nil)
            }
            return nil
        }
    }

    /// What Claude does now, as the chat's last row, when nothing in the chat says it: compacting
    /// the conversation, thinking, with the latest of its words when the Mac streams them, or
    /// writing; `nil` while a step runs (its group says it), while Claude asks, or while it rests.
    /// A run this phone started says whether it thinks; for the Mac's own Claude its last few
    /// replies tell.
    var liveStatus: LiveStatus? {
        _ = statusTick
        guard streamError == nil, unansweredPrompts == 0 else { return nil }
        if phase == .starting { return LiveStatus(kind: .starting(agentName), since: nil, excerpt: nil) }
        // Between turns too: `/compact` runs outside of one.
        if let since = compactingSince { return LiveStatus(kind: .compacting, since: since, excerpt: nil) }
        // A step waiting on the Mac shows as running: the row says what it waits for.
        if desktop?.waitingFor != nil { return LiveStatus(kind: .macWaiting(on: hostWord), since: nil, excerpt: nil) }
        let recent = lastEntryDate.map { Date.now.timeIntervalSince($0) < Self.quietAfter } ?? false
        let busy = phase == .working || desktop?.busy == true || (awaitingClaude && recent)
        guard busy else { return nil }
        // Claude may have finished long ago: a clock counting on from then would say otherwise.
        if isCatchingUp { return LiveStatus(kind: .reconnecting(to: hostName), since: nil, excerpt: nil) }
        guard currentToolText == nil else { return nil }
        if phase == .working, liveThoughtSince != nil {
            return LiveStatus(kind: .thinking, since: liveThoughtSince, excerpt: thoughtExcerpt,
                              translatedExcerpt: translatedThoughtExcerpt, showsOriginalExcerpt: showsOriginalLiveThought)
        }
        let thinks = phase == .working ? runThinks ?? thinksFirst : thinksFirst
        if awaitingClaude, !replyStarted, thinks {
            return LiveStatus(kind: .thinking, since: lastEntryDate, excerpt: nil)
        }
        return LiveStatus(kind: .writing, since: nil, excerpt: nil)
    }

    /// How long a transcript that stopped moving still counts as Claude working, without word
    /// from the Mac.
    private static let quietAfter: TimeInterval = 90

    /// Bumped when the transcript has been quiet too long: the live row goes.
    private var statusTick = 0
    @ObservationIgnored private var quietTask: Task<Void, Never>?

    private func watchQuiet() {
        quietTask?.cancel()
        guard let lastEntryDate else { return }
        let wait = Self.quietAfter - Date.now.timeIntervalSince(lastEntryDate) + 1
        guard wait > 0 else { return }
        quietTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.statusTick += 1
        }
    }

    // MARK: Transcript

    /// Shows what the phone kept, then follows the transcript from where that ends, until the
    /// calling task is cancelled; after a lost connection it tries again at once, then less often.
    /// `opening`: the chat has just come on screen, rather than back to the front with the app.
    func follow(opening: Bool) async {
        isOpening = opening || !isLoaded
        if !isLoaded {
            await openKept()
        }
        var failures = 0
        while !Task.isCancelled {
            do {
                try await subscribe()
            } catch {
                guard !Task.isCancelled else { return }
                streamError = error.localizedDescription
                isReconnecting = false
                // The agent's app didn't open, or the Mac went: the error says which.
                agentStartingSince = nil
                // Without this phone watching, the Mac asks its own questions again.
                expireDesktopPrompts()
            }
            if startsOver {
                startsOver = false
                continue
            }
            // A subscription that held after catching up worked: the tries start over, rather
            // than come ever less often over a day of the Mac's sleeps.
            let held = caughtUpAt.map { Date.now.timeIntervalSince($0) >= Self.steadyAfter } ?? false
            failures = held ? 1 : failures + 1
            let wait = failures == 1 ? 0.3 : min(30, pow(2, Double(failures - 1)))
            let until = Date.now.addingTimeInterval(wait)
            while !retriesNow, Date.now < until, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
            }
            retriesNow = false
        }
    }

    /// The app dropped its connections as it came back from the background: until the transcript
    /// catches up and the run is taken over again, the chat says so instead of showing Claude as
    /// it was when the app left.
    func connectionDropped() {
        isCatchingUp = true
        // The subscription may be on a connection dialed since the sleep, which stays: it starts
        // over all the same, or nothing would tell when the chat has caught up.
        if let subscription {
            startsOver = true
            subscription.cancel()
        }
    }

    /// How long a subscription holds after catching up to count as one that worked.
    private static let steadyAfter: TimeInterval = 10

    /// The lines of a backlog on their way to the chat.
    private final class Backlog {
        var lines: [TranscriptLine] = []
    }

    /// Tries the Mac again now rather than when the wait is over.
    func reconnect() {
        guard isOffline, !isReconnecting else { return }
        isReconnecting = true
        retriesNow = true
    }

    /// The kept lines, built into messages off the main thread, and messages queued offline.
    private func openKept() async {
        let kept = await store.turnEnds(host: hostId, session: sessionId)
        turnEnds = kept + turnEnds.filter { end in !kept.contains { $0.id == end.id } }
        guard transcript.messages.isEmpty, let span = await store.span(host: hostId, session: sessionId) else {
            await showQueued()
            return
        }
        let from = max(span.first, span.next > Self.openLines ? span.next - Self.openLines : 0)
        let lines = await store.lines(host: hostId, session: sessionId, from: from)
        guard !lines.isEmpty else {
            await showQueued()
            return
        }
        let ends = turnEnds
        let built = await Task.detached(priority: .userInitiated) { TranscriptState.build(lines, firstLine: from, turnEnds: ends) }.value
        guard transcript.messages.isEmpty else { return }
        transcript = built
        isLoaded = true
        showFromEnd(after: 0)
        sync()
        syncThoughtTranslations()
        await showQueued()
    }

    /// The chat starts over at its end when the session opens with questions in what came: given
    /// all at once to the chat already on screen, they would read as one just sent, and the chat
    /// would hold the last of them at the top, as it does for a question asked from here.
    private func showFromEnd(after count: Int) {
        guard isOpening else { return }
        let messages = transcript.messages
        if messages.indices.contains(count), messages[count...].contains(where: { $0.direction == .outgoing }) {
            historyGeneration += 1
        }
    }

    /// One subscription, until it ends or `connectionDropped` ends it.
    private func subscribe() async throws {
        caughtUpAt = nil
        startsOver = false
        let reading = Task { try await read() }
        subscription = reading
        defer {
            if subscription == reading { subscription = nil }
        }
        do {
            try await withTaskCancellationHandler {
                try await reading.value
            } onCancel: {
                reading.cancel()
            }
        } catch {
            // Ended to start over: what it was doing gave up, and no connection was lost.
            if reading.isCancelled, !Task.isCancelled { return }
            throw error
        }
    }

    /// Reads one subscription: the backlog since the kept lines, applied at once, then live lines.
    private func read() async throws {
        let backlog = Backlog()
        // Over a relay a long backlog takes seconds, and the subscription before may have been
        // cut short in the middle of it.
        if let kept = transcript.nextLine, let left = unfinished?.lines, let first = left.first, first.line >= kept {
            backlog.lines = left
        }
        unfinished = backlog
        var caughtUp = false
        let from = backlog.lines.last.map { $0.line + 1 } ?? transcript.nextLine
        var says: AsyncStream<Bool>?
        if let watches {
            let (stream, continuation) = AsyncStream<Bool>.makeStream()
            continuation.yield(watches)
            watching = continuation
            says = stream
        }
        defer {
            watching?.finish()
            watching = nil
        }
        let events = host.subscribe(sessionId: sessionId, fromLine: from,
                                    tail: from == nil ? Self.tailLines : Self.catchUpLines, watching: says)
        for try await event in events {
            switch event {
            case .record(let line):
                if caughtUp {
                    let asked = transcript.openQuestions.count
                    // In place: a copy would copy every tool's input and output for one line.
                    apply(line.record)
                    if transcript.openQuestions.count > asked {
                        lookForQuestionsAskedElsewhere()
                    }
                    if !endsAwaitingLines.isEmpty {
                        showTurnEnds(upTo: line.line + 1)
                    }
                    sync()
                    if line.record.items.contains(where: {
                        if case .thinking(let text) = $0 { !text.isEmpty } else { false }
                    }) {
                        syncThoughtTranslations()
                    }
                    keeping.yield([line])
                } else {
                    backlog.lines.append(line)
                }
            case .caughtUp(let next, let first):
                if let from, next < from {
                    // The Mac's transcript is shorter than what was kept: it was rewritten.
                    await startOver()
                    return
                }
                if let from, let first, first > from {
                    // The Mac sent the session's end: what was kept doesn't join up with it. The
                    // chat starts over there, and the store keeps these lines in place of the old.
                    backlog.lines.removeAll { $0.line < first }
                    await rebuild(with: backlog.lines, from: first)
                    historyGeneration += 1
                } else {
                    let shown = transcript.nextLine == nil ? 0 : transcript.messages.count
                    apply(backlog.lines, first: first)
                    showFromEnd(after: shown)
                }
                isOpening = false
                if !backlog.lines.isEmpty {
                    keeping.yield(backlog.lines)
                }
                backlog.lines = []
                if unfinished === backlog { unfinished = nil }
                caughtUp = true
                caughtUpAt = .now
                agentDidOpen()
                isLoaded = true
                streamError = nil
                isReconnecting = false
                if let cwd {
                    Task { await CommandCatalog.shared.refresh(hostId: hostId, cwd: cwd, agent: agent, host: host) }
                }
                // A session on the Mac picks from them too: the phone puts its own over the Mac's.
                Task { await ModelCatalog.shared.refresh(hostId: hostId, agent: agent, host: host) }
                Task { await AgentCatalog.shared.refresh(hostId: hostId, host: host) }
                if runLost || runsOnHost {
                    await rejoinRun()
                }
                isCatchingUp = false
                await sendQueued()
                // What still waits comes next on the stream.
                confirmDesktopPrompts()
                lookForQuestionsAskedElsewhere()
            case .agentStarting:
                // The agent's app was closed: the Mac opens it, which takes a while.
                if agentStartingSince == nil { agentStartingSince = .now }
            case .desktop(let presence):
                setDesktop(presence)
            case .permission(let request):
                desktopRequests.insert(request.requestId)
                unconfirmed.remove(request.requestId)
                // The Mac repeats what still waits after a reconnect: a card put away as the
                // connection dropped comes back.
                if let ref = promptRefs[request.requestId] {
                    if prompt(for: ref)?.answer == .resolvedOnMac {
                        setAnswer(nil, for: ref)
                        leaveToMacIfAsked(request)
                    }
                } else {
                    show(request)
                }
            case .permissionResolved(let requestId):
                requestsAwaitingTool = requestsAwaitingTool.filter { $0.value.requestId != requestId }
                if let ref = promptRefs[requestId], prompt(for: ref)?.answer == nil {
                    setAnswer(.resolvedOnMac, for: ref)
                }
            case .context(let usage):
                if macContext != usage { macContext = usage }
            case .contextBase(let base):
                if contextBase != base { contextBase = base }
            case .compacted(let error):
                endCompacting(error: error.map(compactionError))
            case .desktopRefused(let error):
                if agent == "codex", error.hasPrefix("Codex queue: ") {
                    // A rejected turn also cancels the messages that depended on it.
                    failPending(.waiting)
                }
                macSettingsRefused(error)
            }
        }
    }

    private func failPending(_ state: UserMessage.State) {
        // Mark by id because a failed message moves in the transcript.
        let ids = transcript.pendingOutgoing.compactMap { pending -> String? in
            let message = transcript.messages[pending.index]
            return message.custom?.value(as: UserMessage.self)?.state == state ? message.id : nil
        }
        for id in ids {
            guard let index = index(of: id) else { continue }
            transcript.pendingOutgoing.removeAll { $0.index == index }
            transcript.setUserState(.failed, at: index)
        }
    }

    private func apply(_ record: TimelineRecord) {
        transcript.apply(record)
        // Codex accepts a steer before it reads it. A stopped turn can
        // discard it before the corresponding user item is recorded.
        guard agent == "codex", !transcript.pendingOutgoing.isEmpty else { return }
        for item in record.items {
            switch item {
            case .notice(.interrupted), .turnError: failPending(.steering)
            default: break
            }
        }
    }

    /// A batch of lines as one change of the chat.
    private func apply(_ lines: [TranscriptLine], first: UInt64?) {
        if transcript.nextLine == nil {
            // The first lines: messages the phone had before them (written offline) go after, but
            // for turns' ends, which go among the lines.
            var state = TranscriptState.build(lines, firstLine: first ?? lines.first?.line, expandsSteps: isDetailed, turnEnds: turnEnds)
            let built = Set(state.messages.map(\.id))
            for message in transcript.messages where !built.contains(message.id) {
                let index = state.append(message)
                if let user = message.custom?.value(as: UserMessage.self), TranscriptState.awaitsItsLine(user.state) {
                    state.pendingOutgoing.append((index, user.text))
                }
            }
            transcript = state
            showTurnEnds(upTo: transcript.nextLine ?? 0)
        } else {
            // In place, in one go on the main thread: the chat draws once for all of them.
            for line in lines {
                apply(line.record)
                // A turn's end goes after its last record, before what the next turn said.
                if !endsAwaitingLines.isEmpty {
                    showTurnEnds(upTo: line.line + 1)
                }
            }
        }
        sync()
        syncThoughtTranslations()
        for (toolUseId, request) in requestsAwaitingTool where transcript.toolMessageIndex[toolUseId] != nil {
            requestsAwaitingTool[toolUseId] = nil
            attach(request, toTool: toolUseId)
        }
    }

    private func startOver() async {
        translationTask?.cancel()
        translationTask = nil
        originalThoughtIDs = []
        endLiveThought()
        unfinished = nil
        await store.forget(host: hostId, session: sessionId)
        turnEnds = []
        transcript = TranscriptState()
        transcript.expandsSteps = isDetailed
        promptRefs = [:]
        loosePrompts = [:]
        isLoaded = false
        queueShown = false
        isOpening = true
        historyGeneration += 1
        refreshPrompts()
        sync()
    }

    /// Puts earlier messages before the others: from what the phone kept, or else a page from the
    /// Mac, kept for next time.
    func loadEarlier() {
        guard !isLoadingEarlier, let first = transcript.firstLine, first > 0 else { return }
        isLoadingEarlier = true
        transcript.setEarlier(.loading)
        Task {
            defer { isLoadingEarlier = false }
            do {
                let span = await store.span(host: hostId, session: sessionId)
                var from = first > Self.pageLines ? first - Self.pageLines : 0
                if let span, span.first <= first, span.first < first {
                    from = max(from, span.first)
                } else {
                    let page = try await host.history(sessionId: sessionId, beforeLine: first, limit: Self.pageLines)
                    from = page.fromLine
                    await store.keep(page.lines, host: hostId, session: sessionId)
                }
                let lines = await store.lines(host: hostId, session: sessionId, from: from)
                guard let last = lines.last?.line, last + 1 >= (transcript.nextLine ?? 0) else {
                    transcript.setEarlier(.failed)
                    return
                }
                await rebuild(with: lines, from: from)
            } catch {
                transcript.setEarlier(.failed)
                runError = error.localizedDescription
            }
        }
    }

    /// The chat again from `lines`, with what the phone added that the transcript doesn't have:
    /// messages not yet in it, and prompts still waiting. The messages that were shown come out
    /// the same, with the same ids, below the earlier ones: the chat takes them as a page put
    /// above and stays where it is.
    private func rebuild(with lines: [TranscriptLine], from: UInt64) async {
        let expands = isDetailed
        let ends = turnEnds
        var state = await Task.detached(priority: .userInitiated) {
            TranscriptState.build(lines, firstLine: from, expandsSteps: expands, turnEnds: ends)
        }.value
        let carried = transcript.messages.filter { message in
            guard let user = message.custom?.value(as: UserMessage.self) else { return false }
            return user.state != .delivered && user.state != .sent
        }
        for message in carried {
            let index = state.append(message)
            if let user = message.custom?.value(as: UserMessage.self), TranscriptState.awaitsItsLine(user.state) {
                state.pendingOutgoing.append((index, user.text))
            }
        }
        let waiting = openPrompts
        let askedElsewhere = transcript.openQuestions.filter { transcript.call($0)?.isAskedElsewhere == true }
        transcript = state
        promptRefs = [:]
        loosePrompts = [:]
        for request in waiting {
            show(request)
        }
        for toolUseId in askedElsewhere {
            transcript.updateCall(toolUseId) { $0.isAskedElsewhere = true }
        }
        refreshPrompts()
        sync()
        syncThoughtTranslations()
    }

    /// What the composer and the list read, from the transcript, assigned only when it changed.
    private func sync() {
        if cwd != transcript.cwd { cwd = transcript.cwd }
        if gitBranch != transcript.gitBranch { gitBranch = transcript.gitBranch }
        let tool = transcript.currentToolText
        if currentToolText != tool { currentToolText = tool }
        if lastEntryDate != transcript.lastEntryDate {
            lastEntryDate = transcript.lastEntryDate
            watchQuiet()
        }
        if awaitingClaude != transcript.awaitingClaude { awaitingClaude = transcript.awaitingClaude }
        if replyStarted != transcript.replyStarted { replyStarted = transcript.replyStarted }
        if thinksFirst != transcript.thinksFirst { thinksFirst = transcript.thinksFirst }
        if plan != transcript.plan { plan = transcript.plan }
        if nextStep != transcript.nextStep { nextStep = transcript.nextStep }
        if background != transcript.background { background = transcript.background }
        if diffTotal != transcript.diffTotal { diffTotal = transcript.diffTotal }
        if contextTokens != transcript.contextTokens { contextTokens = transcript.contextTokens }
        if knowsContext != transcript.knowsContext { knowsContext = transcript.knowsContext }
        if mostContextTokens != transcript.mostContextTokens { mostContextTokens = transcript.mostContextTokens }
        if compactAskedAt != nil, transcript.lastCompaction != compactingAfter {
            endCompacting(error: nil)
        }
    }

    private func setDesktop(_ presence: DesktopPresence?) {
        if presence?.busy == true, desktop?.busy != true {
            desktopTurnStartedAt = .now
        } else if presence?.busy != true {
            desktopTurnStartedAt = nil
        }
        if desktop?.settings != presence?.settings {
            // What the Mac runs with now, whatever was picked here.
            pendingMacMode = nil
            pendingMacChoice = nil
        }
        if desktop != presence {
            desktop = presence
        }
        if let held = presence?.messages {
            showHeld(held)
        }
        if presence == nil {
            expireDesktopPrompts()
        }
    }

    /// What the session list knows of the session, before a subscription says more: where its
    /// queued messages should go.
    func seed(from info: SessionInfo) {
        agent = info.agent
        if desktop == nil, let presence = info.desktop {
            desktop = presence
        }
        runsOnHost = info.running
        listed(info)
    }

    /// What the list says of the session that its records may not, as the list changes.
    func listed(_ info: SessionInfo) {
        if listedBranch != info.gitBranch { listedBranch = info.gitBranch }
    }

    /// The Mac repeats what still waits right after catching up; what it doesn't was answered at
    /// the Mac, or went to its dialog, while this app wasn't subscribed.
    private func confirmDesktopPrompts() {
        let open = Set(promptRefs.compactMap { requestId, ref in
            desktopRequests.contains(requestId) && prompt(for: ref)?.answer == nil ? requestId : nil
        })
        guard !open.isEmpty else { return }
        unconfirmed.formUnion(open)
        Task {
            try? await Task.sleep(for: .seconds(2))
            for requestId in open where unconfirmed.contains(requestId) {
                unconfirmed.remove(requestId)
                if let ref = promptRefs[requestId], prompt(for: ref)?.answer == nil {
                    setAnswer(.resolvedOnMac, for: ref)
                }
            }
        }
    }

    /// Marks Claude's questions that no request came here for, a moment after they were asked or
    /// after catching up, when the Mac has repeated what waits: the chat shows them in place, with
    /// where to answer them.
    private func lookForQuestionsAskedElsewhere() {
        Task {
            try? await Task.sleep(for: .seconds(2))
            for toolUseId in transcript.openQuestions where requestsAwaitingTool[toolUseId] == nil {
                guard let call = transcript.call(toolUseId), call.permission == nil, !call.isAskedElsewhere else { continue }
                transcript.updateCall(toolUseId) { $0.isAskedElsewhere = true }
            }
        }
    }

    private func expireDesktopPrompts() {
        for (requestId, ref) in promptRefs where desktopRequests.contains(requestId) && prompt(for: ref)?.answer == nil {
            setAnswer(.resolvedOnMac, for: ref)
        }
        requestsAwaitingTool = requestsAwaitingTool.filter { !desktopRequests.contains($0.value.requestId) }
    }

    // MARK: Pictures

    /// The Mac the pictures come from.
    var pictureHost: RemoteHost { host }

    /// A picture shown over the whole screen.
    var shownPicture: PictureKey?
    /// The pictures the shown one came with, itself among them: the viewer pages through them.
    private(set) var shownAmong: [PictureItem] = []

    /// Shows a picture over the whole screen, among the pictures it came with.
    func show(_ picture: PictureKey, among pictures: [PictureItem]) {
        shownAmong = pictures
        shownPicture = picture
    }

    /// A picture of a line of this session's transcript.
    func pictureItem(_ picture: LinePicture) -> PictureItem {
        let source = ImageSource.line(sessionId: sessionId, line: picture.line, index: picture.place.index)
        let name = picture.place.path.map { URL(fileURLWithPath: $0).lastPathComponent }
        return PictureItem(key: PictureKey(hostId: hostId, source: source), aspect: picture.place.aspect, name: name)
    }

    /// A picture this phone (or another) sent to the Mac, by where the Mac put it.
    func uploadItem(_ path: String) -> PictureItem {
        PictureItem(key: PictureKey(hostId: hostId, source: .upload(path: path)), aspect: nil)
    }

    /// Claude's plan in full, over the chat.
    func showPlan(toolUseId: String) {
        guard let text = transcript.tools[toolUseId]?.planText else { return }
        shownPlan = ShownPlan(id: toolUseId, text: text)
    }

    func showDetails(for toolUseId: String) {
        guard let call = transcript.call(toolUseId) else { return }
        selectedTool = ToolDetail(
            id: toolUseId,
            tool: transcript.tools[toolUseId] ?? Tool(name: call.tool.name),
            output: transcript.toolOutputs[toolUseId],
            pictures: (transcript.toolPictures[toolUseId] ?? []).map(pictureItem),
            state: call.state,
            startedAt: transcript.toolStarted[toolUseId],
            finishedAt: transcript.toolFinished[toolUseId],
            cwd: cwd
        )
    }

    /// Opens or closes a group of steps in the chat.
    func toggleSteps(messageID: String) {
        guard let index = index(of: messageID),
              let group = transcript.messages[index].custom?.value(as: StepGroup.self)
        else { return }
        transcript.setExpanded(!group.isExpanded, at: index)
    }

    /// The usual view, the steps folded into lines, or the detailed one, every step open.
    func setDetailed(_ detailed: Bool) {
        guard detailed != isDetailed else { return }
        isDetailed = detailed
        UserDefaults.standard.set(detailed, forKey: Self.detailedKey)
        transcript.setAllExpanded(detailed)
    }

    static let detailedKey = "chat.detailedSteps"

    /// Every edit of the session that went through, for the changes screen.
    var edits: [FileEdit] { transcript.edits }

    /// The slash commands the composer offers: those of the session's folder.
    var commands: [SlashCommand] { codexQueueOnly ? [] : CommandCatalog.shared.commands(hostId: hostId, cwd: cwd, agent: agent) }

    // MARK: Sending, and the queue for when the Mac is away

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Whatever is said answers the box's question, as on the Mac.
        setAsideNextStep = nextStep?.id
        if isOffline {
            // Written while the Mac is away: it goes when it is back.
            let message = ChatMessage.custom(.outgoing, UserMessage(text: text, state: .queued), date: .now)
            transcript.append(message)
            Task { await queue(text, id: message.id) }
            return
        }
        let message = ChatMessage.custom(.outgoing, UserMessage(text: text, state: .sending), date: .now)
        let index = transcript.append(message)
        transcript.pendingOutgoing.append((index, text))
        Task { await deliver(text, id: message.id) }
    }

    /// The box's question as the chat's last row shows it: once the turn is over, and none once
    /// something is said here.
    var shownNextStep: NextStep? {
        guard let step = nextStep, step.id != setAsideNextStep else { return nil }
        if let kind = status(now: .now)?.kind,
           [.working, .macWorking, .macWaiting, .macBusy, .starting].contains(kind) {
            return nil
        }
        return step
    }

    /// "Send Again": now, or once the Mac is back.
    func retry(messageID: String) {
        guard let index = index(of: messageID),
              let message = transcript.messages[index].custom?.value(as: UserMessage.self)
        else { return }
        if isOffline {
            transcript.setUserState(.queued, at: index)
            Task { await queue(message.text, id: messageID) }
            return
        }
        transcript.setUserState(.sending, at: index)
        transcript.pendingOutgoing.append((index, message.text))
        Task { await deliver(message.text, id: messageID) }
    }

    /// A message that waits for the turn, open for other words.
    var editingMessage: EditingMessage?
    /// Messages being taken back or changed right now: their buttons rest meanwhile.
    private(set) var changingMessages: Set<String> = []

    /// Takes back a message that waits for the turn; once Claude has it, says so instead.
    func withdraw(messageID: String) {
        guard let index = index(of: messageID), waitingText(at: index) != nil, !changingMessages.contains(messageID) else { return }
        changingMessages.insert(messageID)
        Task {
            defer { changingMessages.remove(messageID) }
            do {
                try await host.withdrawMessage(sessionId: sessionId, id: messageID)
                guard let index = self.index(of: messageID) else { return }
                transcript.pendingOutgoing.removeAll { $0.index == index }
                transcript.setUserState(.withdrawn, at: index)
            } catch {
                runError = tooLate(error)
            }
        }
    }

    /// A waiting message can go into the turn under way: the session is open on the Mac with a mod
    /// and a Claude Code that put it there.
    var sendsNow: Bool { desktop?.steers == true || desktop?.hookControl == "ready" }
    var canInterrupt: Bool { !codexQueueOnly || desktop?.hookControl == "ready" }

    /// Sends a message that waits for the turn into the turn under way, as words typed on the Mac
    /// while Claude works: Claude reads it after the tool calls running, and until then the chat
    /// says so. Once Claude has it, says so instead.
    func sendNow(messageID: String) {
        guard sendsNow, let index = index(of: messageID), waitingText(at: index) != nil, !changingMessages.contains(messageID) else { return }
        changingMessages.insert(messageID)
        Task {
            defer { changingMessages.remove(messageID) }
            do {
                try await host.sendMessageNow(sessionId: sessionId, id: messageID)
                guard let index = self.index(of: messageID), waitingText(at: index) != nil else { return }
                transcript.setUserState(.steering, at: index)
            } catch {
                runError = tooLate(error)
            }
        }
    }

    /// Messages the Mac listed as held for the session: one it no longer lists has gone to Claude.
    /// One it never listed may be on its way to it, the frame that lists it still to come.
    private var heldOnMac: Set<String> = []

    /// The messages the Mac holds for the session that Claude doesn't have yet. Those the chat
    /// shows take their state from it; those it doesn't, written on another device or before the
    /// app was opened anew, come in where messages on their way are, unless the transcript has
    /// them already. One the Mac held and holds no more went to Claude.
    private func showHeld(_ held: [HeldMessage]) {
        let listed = Set(held.map(\.id))
        for index in transcript.messages.indices {
            let id = transcript.messages[index].id
            guard heldOnMac.contains(id), !listed.contains(id),
                  let user = transcript.messages[index].custom?.value(as: UserMessage.self),
                  user.state == .waiting || user.state == .steering
            else { continue }
            transcript.setUserState(.sent, at: index)
        }
        heldOnMac = listed
        for message in held {
            let state: UserMessage.State = message.now ? .steering : .waiting
            if let index = index(of: message.id), let user = transcript.messages[index].custom?.value(as: UserMessage.self) {
                // Sent now or reworded from another device; one still being sent from here is
                // marked once the Mac says it took it.
                guard [.waiting, .steering, .sent].contains(user.state) else { continue }
                if user.state != state { transcript.setUserState(state, at: index) }
                if user.text != message.text {
                    transcript.setUserText(message.text, at: index)
                    if let pending = transcript.pendingOutgoing.firstIndex(where: { $0.index == index }) {
                        transcript.pendingOutgoing[pending].text = message.text
                    }
                }
                continue
            }
            guard !transcript.hasDelivered(message.text, since: message.at) else { continue }
            let index = transcript.append(.custom(id: message.id, .outgoing, UserMessage(text: message.text, state: state), date: message.at))
            transcript.pendingOutgoing.append((index, message.text))
        }
    }

    /// Opens a waiting message for other words.
    func edit(messageID: String) {
        guard let index = index(of: messageID), let text = waitingText(at: index) else { return }
        editingMessage = EditingMessage(id: messageID, text: text)
    }

    /// Puts the new words in the waiting message, on the Mac and here.
    func saveEdit(_ editing: EditingMessage, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        editingMessage = nil
        guard !text.isEmpty, text != editing.text, let index = index(of: editing.id), waitingText(at: index) != nil else { return }
        changingMessages.insert(editing.id)
        Task {
            defer { changingMessages.remove(editing.id) }
            do {
                try await host.editMessage(sessionId: sessionId, id: editing.id, text: text)
                guard let index = self.index(of: editing.id) else { return }
                transcript.setUserText(text, at: index)
                if let pending = transcript.pendingOutgoing.firstIndex(where: { $0.index == index }) {
                    transcript.pendingOutgoing[pending].text = text
                }
            } catch {
                runError = tooLate(error)
            }
        }
    }

    private func waitingText(at index: Int) -> String? {
        guard let message = transcript.messages[index].custom?.value(as: UserMessage.self), message.state == .waiting else { return nil }
        return message.text
    }

    /// The Mac's no, in the app's words: the agent got there first.
    private func tooLate(_ error: any Error) -> String {
        error.localizedDescription.contains("already has") ? String(localized: "\(agentName) has already read this message") : error.localizedDescription
    }

    private func queue(_ text: String, id: String) async {
        await store.enqueue(LocalStore.Queued(id: id, host: hostId, session: sessionId, text: text, createdAt: .now))
    }

    private func index(of messageID: String) -> Int? {
        transcript.messages.lastIndex { $0.id == messageID }
    }

    /// - Parameter requeues: a message that waited for the Mac waits again if it went away; one
    ///   sent now says it didn't go, for the person to send again.
    private func deliver(_ text: String, id: String, requeues: Bool = false) async {
        runError = nil
        do {
            if runIsClosing {
                await waitForRunToEnd()
            }
            if run == nil, runLost || runsOnHost || rejoining != nil {
                // A second run in the session the Mac would refuse: the message goes to the one there.
                await rejoinRun()
            }
            // Sent during a turn, it waits on the Mac for the turn to end.
            var waits = (run != nil && phase == .working) || desktop?.busy == true || codexQueueOnly
            if let run {
                try await send(text, id: id, to: run)
            } else if desktop != nil || isHostedAgent {
                // Another agent's session is its host's to run, which the Mac opens if it is closed:
                // the daemon runs only Claude Code itself.
                try await host.desktop(sessionId: sessionId, .message(text, id: id))
            } else {
                do {
                    try await startRun(with: text, id: id)
                } catch let error where Self.isAlreadyRunning(error) {
                    // The Mac runs Claude in the session already, which this phone didn't know: the
                    // message goes to that run, or begins the next one if that has just ended.
                    phase = .idle
                    runsOnHost = true
                    await rejoinRun()
                    if let run {
                        waits = phase == .working
                        try await send(text, id: id, to: run)
                    } else {
                        try await startRun(with: text, id: id)
                    }
                }
            }
            await store.dequeue(id)
            if let index = index(of: id), transcript.messages[index].custom?.value(as: UserMessage.self)?.state == .sending {
                transcript.setUserState(waits ? .waiting : .sent, at: index)
            }
        } catch {
            if run == nil {
                phase = .idle
            }
            guard let index = index(of: id) else { return }
            transcript.pendingOutgoing.removeAll { $0.index == index }
            if requeues, RemoteError.isOffline(error) {
                // The Mac went away again: it goes when it is back.
                transcript.setUserState(.queued, at: index)
                await queue(text, id: id)
            } else if RemoteError.isOffline(error) {
                transcript.setUserState(.failed, at: index)
                await store.dequeue(id)
            } else {
                transcript.setUserState(.failed, at: index)
                await store.dequeue(id)
                // A Mac from before runs could be taken over says no while Claude is still at it.
                runError = Self.isAlreadyRunning(error)
                    ? String(localized: "\(agentName) is still working in this session on \(hostWord). Send it once \(agentName) is done.")
                    : error.localizedDescription
            }
        }
    }

    private func startRun(with text: String, id: String) async throws {
        phase = .starting
        let asked = choice.request(in: models)
        let run = try await host.run(RunRequest(sessionId: sessionId, prompt: text, permissionMode: mode, model: asked.model,
                                                thinking: asked.thinking, effort: asked.effort, fast: asked.fast))
        attach(run, events: run.events())
        runMessageID = id
    }

    /// A message into this phone's run: during a turn it waits for the turn to end; between turns
    /// it begins one.
    private func send(_ text: String, id: String, to run: RunChannel) async throws {
        try await run.send(text, id: id)
        if phase == .idle { beginTurn() }
    }

    /// Claude begins a turn in the run: a message between turns, or its own as work it left in the
    /// background ends.
    private func beginTurn() {
        phase = .working
        stopAsked = false
        runStartedAt = .now
    }

    private static func isAlreadyRunning(_ error: any Error) -> Bool {
        error.localizedDescription.contains("already running")
    }

    /// Messages written while the Mac was away, shown where they were left.
    private func showQueued() async {
        guard !queueShown else { return }
        queueShown = true
        for item in await store.queued(host: hostId) where item.session == sessionId && index(of: item.id) == nil {
            transcript.append(.custom(id: item.id, .outgoing, UserMessage(text: item.text, state: .queued), date: item.createdAt))
        }
    }

    /// Sends what waited for the Mac, oldest first.
    func sendQueued() async {
        await showQueued()
        let queued = transcript.messages.filter { $0.custom?.value(as: UserMessage.self)?.state == .queued }
        for message in queued {
            guard let index = index(of: message.id), let user = message.custom?.value(as: UserMessage.self) else { continue }
            transcript.setUserState(.sending, at: index)
            transcript.pendingOutgoing.append((index, user.text))
            await deliver(user.text, id: message.id, requeues: true)
            // One run at a time: the next goes once Claude has taken this one.
            if run != nil { await waitForRunToEnd() }
        }
    }

    // MARK: Running Claude

    /// Takes over a run, e.g. one started from the new-session screen.
    func attach(_ run: RunChannel, events: AsyncThrowingStream<RunEvent, any Error>) {
        self.run = run
        runIsClosing = false
        turnFollows = false
        stopAsked = false
        runTasks = []
        runStartedAt = .now
        // A model with effort thinks as it sees fit: the transcript tells.
        runThinks = choice.request(in: models).thinking
        runMessageID = nil
        runReachedClaude = false
        phase = .working
        Task { await consume(run, events: events) }
    }

    private func consume(_ run: RunChannel, events: AsyncThrowingStream<RunEvent, any Error>) async {
        do {
            for try await event in events {
                switch event {
                case .failure, .finished: break
                // Anything else comes once Claude has the message.
                default: runReachedClaude = true
                }
                switch event {
                case .permission(let request):
                    show(request)
                case .turnStarted:
                    // A turn of Claude's own, as work it left in the background ends, or one a
                    // message from another window began.
                    if phase == .idle { beginTurn() }
                case .thinkingStarted:
                    beginThought()
                case .thinking(let words):
                    noteThought(words)
                case .thinkingEnded:
                    // The thought is in the chat.
                    endLiveThought()
                case .tasks(let tasks):
                    runTasks = tasks.map { (id: $0.id, title: $0.title ?? String(localized: "task")) }
                case .compacting(let since):
                    runCompactingSince = since
                case .turnEnded(let report):
                    if report.outcome == .failed || report.outcome == .stepLimit && report.error != nil {
                        runError = explain(report.error ?? String(localized: "\(agentName) ended the turn with an error"))
                    }
                    showTurnEnd(turnSummary(of: report), atLine: report.nextLine)
                    if turnFollows {
                        // The message that waited is the next turn: the run stays open to answer
                        // what Claude asks in it.
                        turnFollows = false
                        stopAsked = false
                        runStartedAt = .now
                    } else if !runTasks.isEmpty {
                        // Claude stays for the work it left in the background, and takes a turn of
                        // its own as it ends: the run stays open for that, and for messages meanwhile.
                        phase = .idle
                        runStartedAt = nil
                        endLiveThought()
                    } else {
                        // One turn per run: Claude exits after it, and the next message resumes the session.
                        runIsClosing = true
                        await run.finish()
                    }
                case .messageSent(let id):
                    // Claude has it: it can no longer be changed or taken back.
                    turnFollows = true
                    if let index = index(of: id), transcript.messages[index].custom?.value(as: UserMessage.self)?.state == .waiting {
                        transcript.setUserState(.sent, at: index)
                    }
                case .permissionResolved(let requestId):
                    // Answered from a notification or another window, or Claude no longer asks: it
                    // waits no more.
                    if let ref = promptRefs[requestId], prompt(for: ref)?.answer == nil {
                        setAnswer(.resolvedOnMac, for: ref)
                    }
                case .failure(let message):
                    runError = explain(message)
                    if !runReachedClaude { markNotSent() }
                case .finished(_, let exitCode):
                    if let exitCode, exitCode != 0, runError == nil, !stopAsked {
                        runError = String(localized: "\(agentName) exited with code \(Int(exitCode))")
                    }
                case .started, .unknown:
                    break
                }
            }
        } catch {
            // The connection is lost, usually with the app in the background. Claude goes on on the
            // Mac, its questions wait there, and the phone takes the run over as soon as it can.
            guard self.run === run else { return }
            self.run = nil
            runLost = true
            // Claude says nothing of a compaction to a client that comes back in the middle of it.
            runCompactingSince = nil
            endLiveThought()
            Task { await rejoinRun() }
            return
        }
        // Another stream took the run over: this phone's own, after a connection it lost.
        guard self.run === run else { return }
        endRun()
    }

    /// The run is over for this phone: what it asked can't be answered from here any more.
    private func endRun() {
        requestsAwaitingTool = requestsAwaitingTool.filter { desktopRequests.contains($0.value.requestId) }
        for (requestId, ref) in promptRefs where !desktopRequests.contains(requestId) && prompt(for: ref)?.answer == nil {
            setAnswer(.expired, for: ref)
        }
        run = nil
        runLost = false
        runIsClosing = false
        turnFollows = false
        stopAsked = false
        runTasks = []
        runStartedAt = nil
        runThinks = nil
        runCompactingSince = nil
        endLiveThought()
        phase = .idle
    }

    /// Takes over the run Claude may still be on in the session: the one whose connection was lost,
    /// or one the session list says goes on. Claude's questions, "Stop" and the live line come back
    /// with it. Offline, the run stays lost until the Mac is back; once the Mac says nothing runs
    /// there, what the run did is in the transcript.
    private func rejoinRun() async {
        // A try under way may have begun before the Mac was back: once it's over, one more.
        while let rejoining {
            await rejoining.value
        }
        guard run == nil, runLost || runsOnHost else { return }
        let task = Task {
            await takeOverRun()
            rejoining = nil
        }
        rejoining = task
        await task.value
    }

    private func takeOverRun() async {
        guard run == nil else { return }
        do {
            let attached = try await host.attachRun(sessionId: sessionId)
            runsOnHost = false
            guard let attached else {
                if runLost, run == nil { endRun() }
                return
            }
            // The stream the run had ends, even one this phone started it on meanwhile: its events
            // come here now.
            run = attached.channel
            runLost = false
            runIsClosing = false
            // The run tells again what Claude left in the background.
            runTasks = []
            runStartedAt = attached.inTurn ? attached.startedAt : nil
            // Claude has the message: the run began with it.
            runReachedClaude = true
            phase = attached.inTurn ? .working : .idle
            Task { await consume(attached.channel, events: attached.channel.events()) }
        } catch {
            guard !RemoteError.isOffline(error) else { return }
            runsOnHost = false
            guard runLost else { return }
            // A Mac from before runs could be taken over, or one that couldn't say: what became of
            // the run, the transcript tells.
            transcript.append(.custom(.incoming, Notice(text: String(localized: "Connection to \(hostWord) lost — \(agentName) may have kept working there"))))
            endRun()
        }
    }

    /// Switches a recorded thought row between its translation and its original text.
    func toggleThoughtOriginal(messageID: String) {
        guard let index = index(of: messageID),
              let showsOriginal = transcript.toggleThoughtOriginal(at: index)
        else { return }
        if showsOriginal {
            originalThoughtIDs.insert(messageID)
        } else {
            originalThoughtIDs.remove(messageID)
        }
    }

    /// Switches the live thinking snippet between its translation and its original text.
    func toggleLiveThoughtOriginal() {
        showsOriginalLiveThought.toggle()
    }

    /// Translates recorded thoughts and the active live snippet when enabled, or clears
    /// translations when disabled.
    func syncThoughtTranslations() {
        translationTask?.cancel()
        translationTask = nil

        guard ThoughtTranslation.shared.isEnabled else {
            liveThoughtTranslationTask?.cancel()
            liveThoughtTranslationTask = nil
            pendingThoughtExcerpt = nil
            translatedThoughtExcerpt = nil
            showsOriginalLiveThought = false
            transcript.clearThoughtTranslations()
            return
        }

        var missing: [(id: String, text: String)] = []
        for entry in transcript.thoughtTextEntries where entry.thought.translation == nil {
            if let hit = ThoughtTranslation.shared.cached(entry.thought.text), let index = index(of: entry.id) {
                transcript.setThoughtTranslation(hit, showsOriginal: originalThoughtIDs.contains(entry.id), at: index)
            } else {
                missing.append((entry.id, entry.thought.text))
            }
        }

        if !missing.isEmpty {
            let ordered = Array(missing.reversed())
            translationTask = Task { [weak self] in
                for item in ordered {
                    if Task.isCancelled { return }
                    guard let translated = await ThoughtTranslation.shared.translate(item.text) else { continue }
                    guard let self, !Task.isCancelled, let index = self.index(of: item.id) else { continue }
                    self.transcript.setThoughtTranslation(translated, showsOriginal: self.originalThoughtIDs.contains(item.id), at: index)
                }
            }
        }

        if liveThoughtSince != nil, let excerpt = pendingThoughtExcerpt ?? thoughtExcerpt, translatedThoughtExcerpt == nil {
            if let hit = ThoughtTranslation.shared.cached(excerpt) {
                thoughtExcerpt = excerpt
                translatedThoughtExcerpt = hit
                pendingThoughtExcerpt = nil
            } else {
                translateLiveExcerpt(excerpt)
            }
        }
    }

    /// Claude begins a thought.
    private func beginThought() {
        liveThoughtTranslationTask?.cancel()
        liveThoughtTranslationTask = nil
        pendingThoughtExcerpt = nil
        liveThought = ""
        excerptShownAt = .distantPast
        liveThoughtSince = .now
        thoughtExcerpt = nil
        translatedThoughtExcerpt = nil
        showsOriginalLiveThought = false
    }

    /// More words of the thought under way.
    private func noteThought(_ words: String) {
        if liveThoughtSince == nil { liveThoughtSince = .now }
        liveThought += words
        // A new line every few seconds: one for each word would flicker.
        guard Date.now.timeIntervalSince(excerptShownAt) >= 3, let excerpt = LiveStatus.excerpt(of: liveThought),
              excerpt != (pendingThoughtExcerpt ?? thoughtExcerpt)
        else { return }
        excerptShownAt = .now

        guard ThoughtTranslation.shared.isEnabled else {
            thoughtExcerpt = excerpt
            translatedThoughtExcerpt = nil
            return
        }
        if let hit = ThoughtTranslation.shared.cached(excerpt) {
            liveThoughtTranslationTask?.cancel()
            liveThoughtTranslationTask = nil
            pendingThoughtExcerpt = nil
            thoughtExcerpt = excerpt
            translatedThoughtExcerpt = hit
            return
        }
        if showsOriginalLiveThought {
            thoughtExcerpt = excerpt
            translatedThoughtExcerpt = nil
        }
        translateLiveExcerpt(excerpt)
    }

    private func translateLiveExcerpt(_ excerpt: String) {
        liveThoughtTranslationTask?.cancel()
        pendingThoughtExcerpt = excerpt
        liveThoughtTranslationTask = Task { [weak self] in
            let translated = await ThoughtTranslation.shared.translate(excerpt)
            guard let self, !Task.isCancelled, self.liveThoughtSince != nil else { return }
            self.pendingThoughtExcerpt = nil
            self.thoughtExcerpt = excerpt
            self.translatedThoughtExcerpt = translated
        }
    }

    private func endLiveThought() {
        liveThoughtTranslationTask?.cancel()
        liveThoughtTranslationTask = nil
        pendingThoughtExcerpt = nil
        liveThought = ""
        if liveThoughtSince != nil { liveThoughtSince = nil }
        if thoughtExcerpt != nil { thoughtExcerpt = nil }
        if translatedThoughtExcerpt != nil { translatedThoughtExcerpt = nil }
        if showsOriginalLiveThought { showsOriginalLiveThought = false }
    }

    /// The turn's end in the chat, as the run measured it: for a subscription, which pays nothing
    /// per turn, the share of its limit the turn took; the session's price at the API's prices only
    /// for an account without limits.
    private func turnSummary(of report: TurnReport) -> TurnSummary {
        let outcome: TurnSummary.Outcome = switch report.outcome {
        case .stopped: .stopped
        case .stepLimit: .stepLimit
        case .failed: .failed
        case .done, .unknown: .done
        }
        return TurnSummary(outcome: outcome, duration: report.duration, steps: report.steps, costUSD: report.sessionCostUSD,
                           limitShare: report.limitShare)
    }

    /// Puts a turn's end in the chat once the transcript has the turn's last records: those up to
    /// `line`, the count the Mac took as the turn ended. Shown at once by a Mac that doesn't count,
    /// and after a few seconds if the records don't come.
    private func showTurnEnd(_ summary: TurnSummary, atLine line: UInt64?) {
        guard let line, (transcript.nextLine ?? 0) < line else {
            appendTurnEnd(summary, line: line ?? transcript.nextLine ?? 0)
            return
        }
        endsAwaitingLines.append((summary, line))
        Task {
            try? await Task.sleep(for: .seconds(3))
            showTurnEnds(upTo: .max)
        }
    }

    /// The turns' ends whose records the transcript has up to `next`, the line it awaits.
    private func showTurnEnds(upTo next: UInt64) {
        while let end = endsAwaitingLines.first, end.line <= next {
            endsAwaitingLines.removeFirst()
            appendTurnEnd(end.summary, line: end.line)
        }
    }

    /// The turn's end with what its edits changed, which the transcript has by now, kept to go
    /// after the transcript's lines before `line` when the chat is built anew.
    private func appendTurnEnd(_ summary: TurnSummary, line: UInt64) {
        var summary = summary
        summary.changes = turnChanges()
        let before = turnEnds.count(where: { $0.line == line })
        let end = TurnEnd(id: before == 0 ? "end.\(line)" : "end.\(line).\(before)", line: line, summary: summary)
        turnEnds.append(end)
        transcript.append(end)
        Task { await store.keep(end, host: hostId, session: sessionId) }
    }

    /// What the turn now ending changed: the edits since the last message of yours.
    func turnChanges() -> TurnChanges? {
        let start = transcript.messages.lastIndex { $0.direction == .outgoing } ?? 0
        return transcript.changes(since: start)
    }

    /// Answers what the agent waits on with one of the replies its `ask` offers, wherever it
    /// waits: in the session open on the Mac, or in the Mac's run, which this app follows or not.
    func answer(_ request: PermissionRequest, _ reply: Reply) {
        guard let ref = promptRefs[request.requestId] else { return }
        let ownRun = !isFromMac(request) && !elsewhereRequests.contains(request.requestId)
        if ownRun, run == nil, !runLost {
            // The run ended before the answer.
            setAnswer(.expired, for: ref)
            return
        }
        deniedLast = !reply.allows && reply != .pass
        if let mode = mode(after: reply) {
            if isFromMac(request), request.ask.kind != .plan {
                // The session on the Mac takes it with the answer (a plan only its own card starts).
                pendingMacMode = mode
            }
            // The next message from here goes on in it, not back into planning.
            self.mode = mode
        }
        setAnswer(reply == .pass ? .passedToMac : reply.allows ? .allowed : .denied, for: ref)
        Task {
            do {
                try await host.reply(reply, to: request.requestId, in: sessionId)
            } catch {
                // Answered at the Mac or elsewhere in the meantime, unless it is this app's own run's.
                setAnswer(ownRun ? nil : .resolvedOnMac, for: ref)
                runError = error.localizedDescription
            }
        }
    }

    /// The mode the session goes on in after the reply: a plan's, or the agent's that edits
    /// without asking, or its Auto.
    private func mode(after reply: Reply) -> String? {
        switch reply {
        case .approve(let mode): mode
        case .allowAlways("edits"): agentInfo?.mode(of: .acceptEdits)?.id
        case .allowAlways("auto"): agentInfo?.mode(of: .auto)?.id
        default: nil
        }
    }

    /// Whether the agent has a mode of this kind among those a person picks.
    func offersMode(_ kind: AgentMode.Kind) -> Bool {
        agentInfo?.mode(of: kind)?.offered == true
    }

    /// What one of the agent's modes is; none until the Mac has listed them.
    func modeKind(_ id: String?) -> AgentMode.Kind? {
        agentInfo?.mode(id)?.kind
    }

    /// A refusal of `request`, with what the agent reads of it when it reads one: the person's
    /// note, and where it came from.
    static func denial(of request: PermissionRequest, note: String = "") -> Reply {
        guard request.ask.deniesWithNote else { return .deny(message: nil) }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        #if os(macOS)
        let message = note.isEmpty ? String(localized: "Denied in the Aeon app.") : String(localized: "Denied in the Aeon app: \(note)")
        #else
        let message = note.isEmpty ? String(localized: "Denied from the phone.") : String(localized: "Denied from the phone: \(note)")
        #endif
        return .deny(message: message)
    }

    /// What the agent reads when told to revise its plan, with what to change.
    static func revision(_ note: String) -> Reply {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return .revise(message: note.isEmpty ? String(localized: "Revise the plan.") : String(localized: "Revise the plan: \(note)"))
    }

    /// Leaves the agent's questions unanswered, telling it so when it reads why.
    static func declining(_ request: PermissionRequest) -> Reply {
        guard request.ask.deniesWithNote else { return .deny(message: nil) }
        return .deny(message: String(localized: "The person chose not to answer the questions."))
    }

    /// What the Mac says waits in its sessions: what its run here asks while another client follows
    /// the run is shown as if this app followed it, and goes when it no longer waits.
    func adopt(_ waiting: [WaitingDecision]) {
        let mine = waiting.filter { $0.sessionId == sessionId && $0.heldBy == .run }
        if run == nil {
            for decision in mine where promptRefs[decision.request.requestId] == nil {
                elsewhereRequests.insert(decision.request.requestId)
                show(decision.request)
            }
        }
        let still = Set(mine.map(\.request.requestId))
        for requestId in elsewhereRequests where !still.contains(requestId) {
            elsewhereRequests.remove(requestId)
            if let ref = promptRefs[requestId], prompt(for: ref)?.answer == nil {
                setAnswer(.resolvedOnMac, for: ref)
            }
        }
    }

    /// Allows every plain request that waits, as the agent asked them.
    func allowAll() {
        for request in plainPrompts where request.ask.allows {
            answer(request, .allow)
        }
    }

    /// Leaves a request from the Mac's agent to the person at the Mac: it shows its own dialog there.
    func passToMac(_ request: PermissionRequest) {
        guard canPassToMac, isFromMac(request) else { return }
        answer(request, .pass)
    }

    /// A call whose decision this device left to the agent's own window, which hasn't answered it
    /// yet: the bar over the field says where it waits. The daemon withdraws a passed decision from
    /// every device at once, so only the call's state tells that it still waits.
    var waitsInAgentWindow: Bool {
        guard decidesBeside else { return false }
        return promptRefs.values.contains { ref in
            guard case .tool(let toolUseId) = ref, prompt(for: ref)?.answer == .passedToMac else { return false }
            return transcript.call(toolUseId)?.state == .running
        }
    }

    // MARK: Context

    /// How full the context window is, for the session's panel; no fill until Claude answers. The
    /// fill comes from the transcript, which has every answer as it lands; the window from the Mac's
    /// Claude, when it measured it. What fills it is as `/context` there says, or else as the
    /// transcript records Claude's requests.
    var context: ContextFill {
        ContextFill(
            tokens: knowsContext ? contextTokens : macContext?.tokens,
            window: macContext?.window ?? ContextFill.guessedWindow(mostTokens: mostContextTokens),
            base: macContext?.parts.map { ContextBase(system: $0.system, tools: $0.tools) } ?? contextBase,
            compactAt: macContext?.compactAt
        )
    }

    /// The conversation can be compacted from here: only a session open in Claude on the Mac,
    /// through a mod there that can (the daemon says so; one that measures the context can too).
    /// A run of the phone's own has no way to.
    var canCompact: Bool { !codexQueueOnly && desktop != nil && (desktop?.compacts == true || macContext != nil) }

    /// Compacts the conversation of the Mac's Claude, as `/compact` there; between turns only.
    func compact() {
        guard desktop != nil, desktop?.busy != true, !isCompacting else { return }
        compactAskedAt = .now
        compactingAfter = transcript.lastCompaction
        compactingGivesUp?.cancel()
        // The Mac tells when it is done; if that word is lost, the panel doesn't wait for good.
        compactingGivesUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled else { return }
            self?.endCompacting(error: nil)
        }
        Task {
            do {
                try await host.desktop(sessionId: sessionId, .compact)
            } catch {
                endCompacting(error: compactionError(error.localizedDescription))
            }
        }
    }

    private func endCompacting(error: String?) {
        compactingGivesUp?.cancel()
        compactingGivesUp = nil
        if compactAskedAt != nil { compactAskedAt = nil }
        if let error { runError = error }
    }

    /// Why the Mac didn't compact, in the app's words where they are known.
    private func compactionError(_ reason: String) -> String {
        if reason.contains("is working") {
            return String(localized: "\(agentName) is still working: the conversation can be compacted once it's done")
        }
        if reason.contains("not open") {
            return String(localized: "The session is no longer open on \(hostWord)")
        }
        return String(localized: "Couldn't compact the conversation: \(reason)")
    }

    func interrupt() {
        guard canInterrupt else { return }
        if let run {
            stopAsked = true
            Task { try? await run.interrupt() }
        } else if runLost {
            stopAsked = true
            // Back from the background before the run is: it stops once taken over.
            Task {
                await rejoinRun()
                try? await run?.interrupt()
            }
        } else if desktop != nil {
            Task {
                do {
                    try await host.desktop(sessionId: sessionId, .interrupt)
                } catch {
                    runError = error.localizedDescription
                }
            }
        }
    }

    /// Whether the model can be let go: nothing runs, waits or is on its way in it.
    var isIdle: Bool {
        run == nil && phase == .idle && openPrompts.isEmpty && !transcript.messages.contains {
            $0.custom?.value(as: UserMessage.self)?.state == .sending
        }
    }

    // MARK: Permission prompts

    /// Shows a permission request on its tool call's card. The run's events usually beat the
    /// transcript to the phone, so a request may wait a moment for its card.
    private func show(_ request: PermissionRequest) {
        if arrivals[request.requestId] == nil {
            arrivals[request.requestId] = (transcript.messages.count, nextArrival)
            nextArrival += 1
        }
        guard let toolUseId = request.toolUseId else {
            hold(request)
            return
        }
        if transcript.toolMessageIndex[toolUseId] != nil {
            attach(request, toTool: toolUseId)
            return
        }
        requestsAwaitingTool[toolUseId] = request
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if let request = requestsAwaitingTool.removeValue(forKey: toolUseId) {
                hold(request)
            }
        }
    }

    private func attach(_ request: PermissionRequest, toTool toolUseId: String) {
        // A request whose card shows up after the run ended can no longer be answered.
        let prompt = PermissionPrompt(request: request, answer: isAnswerable(request) ? nil : .expired)
        transcript.updateCall(toolUseId) { $0.permission = prompt }
        promptRefs[request.requestId] = .tool(toolUseId)
        refreshPrompts()
        leaveToMacIfAsked(request)
    }

    private func leaveToMacIfAsked(_ request: PermissionRequest) {
        if decidesOnMac, isFromMac(request), openPrompts.contains(request) {
            passToMac(request)
        }
    }

    /// A request whose tool call never showed up in the transcript (a subagent's): asked over the
    /// field, without a card in the chat.
    private func hold(_ request: PermissionRequest) {
        loosePrompts[request.requestId] = PermissionPrompt(request: request, answer: isAnswerable(request) ? nil : .expired)
        promptRefs[request.requestId] = .loose(request.requestId)
        refreshPrompts()
        leaveToMacIfAsked(request)
    }

    private func prompt(for ref: PromptRef) -> PermissionPrompt? {
        switch ref {
        case .tool(let toolUseId):
            return transcript.call(toolUseId)?.permission
        case .loose(let requestId):
            return loosePrompts[requestId]
        }
    }

    private func setAnswer(_ answer: PermissionPrompt.Answer?, for ref: PromptRef) {
        switch ref {
        case .tool(let toolUseId):
            transcript.updateCall(toolUseId) { call in
                if call.permission != nil { call.permission?.answer = answer }
            }
        case .loose(let requestId):
            loosePrompts[requestId]?.answer = answer
        }
        refreshPrompts()
    }

    /// The unanswered requests, in order: worked out when a prompt changes, not on every line.
    private func refreshPrompts() {
        let open = promptRefs.values
            .compactMap { ref -> (position: Int, order: Int, request: PermissionRequest)? in
                guard let prompt = prompt(for: ref), prompt.answer == nil else { return nil }
                let arrival = arrivals[prompt.request.requestId]
                let position = switch ref {
                case .tool(let toolUseId): transcript.toolMessageIndex[toolUseId] ?? .max
                case .loose: arrival?.position ?? .max
                }
                return (position, arrival?.order ?? .max, prompt.request)
            }
            .sorted { ($0.position, $0.order) < ($1.position, $1.order) }
            .map(\.request)
        if open != openPrompts {
            // Those answered while others wait count on: `2 of 3`.
            let gone = openPrompts.filter { !open.contains($0) }.count
            answeredInRow = open.isEmpty ? 0 : answeredInRow + gone
            openPrompts = open
        }
    }

    private func waitForRunToEnd() async {
        for _ in 0..<300 where run != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Adds what to do on the Mac to errors that need it there.
    /// The run's message never reached Claude: it says so, to be sent again.
    private func markNotSent() {
        guard let id = runMessageID, let index = index(of: id) else { return }
        transcript.pendingOutgoing.removeAll { $0.index == index }
        transcript.setUserState(.failed, at: index)
        runMessageID = nil
    }

    private func explain(_ error: String) -> String {
        // `working directory /Volumes/LVM/Numen does not exist`
        if error.hasPrefix("working directory "), error.hasSuffix(" does not exist") {
            let path = String(error.dropFirst("working directory ".count).dropLast(" does not exist".count))
            return path.hasPrefix("/Volumes/")
                ? String(localized: "The session's folder isn't on \(hostWord): \(path). Looks like its disk isn't connected.")
                : String(localized: "The session's folder isn't on \(hostWord): \(path).")
        }
        if error.localizedCaseInsensitiveContains("not logged in") {
            guard let pairedHost, !pairedHost.isMac else {
                return String(localized: "Claude on the Mac isn't signed in. In Terminal on the Mac, run claude, then /login, then choose “Restart Daemon” in the Aeon menu.")
            }
            return String(localized: "Claude on \(hostWord) isn't signed in. On the server, run claude, then /login, then systemctl restart aeond.")
        }
        return error
    }
}

extension RemoteError {
    /// Whether the error is the Mac being out of reach, rather than the Mac saying no.
    static func isOffline(_ error: any Error) -> Bool {
        let text = error.localizedDescription
        return ["did not answer", "could not connect", "timed out", "connection", "network", "not connected"]
            .contains { text.localizedCaseInsensitiveContains($0) }
    }
}

/// A message that waits for the turn, open for other words.
struct EditingMessage: Identifiable, Hashable {
    let id: String
    let text: String
}

/// Claude's plan, open in full.
struct ShownPlan: Identifiable, Hashable {
    let id: String
    let text: String
}

/// What Claude does now, as the chat's last row: thinking (since when, and the latest of its
/// words when the Mac streams them), writing, starting, or compacting the conversation; or that
/// the phone is getting back to the Mac to find out.
struct LiveStatus: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case thinking
        case writing
        /// The agent's process starts: its name.
        case starting(String)
        /// Claude Code compacts the conversation: no step of Claude's shows meanwhile.
        case compacting
        /// Back from the background, the phone doesn't know yet: the Mac's name.
        case reconnecting(to: String)
        /// The Mac's own Claude waits for the person there (a permission, a question, a dialog):
        /// the Mac's word.
        case macWaiting(on: String)
    }

    static let id = "live-status"

    let kind: Kind
    let since: Date?
    let excerpt: String?
    var translatedExcerpt: String? = nil
    var showsOriginalExcerpt: Bool = false

    /// The last sentence Claude finished thinking, short enough for two lines; `nil` until one ends.
    static func excerpt(of thought: String) -> String? {
        let flat = PlanOutline.inline(thought.replacingOccurrences(of: "\n", with: " "))
        let ends: Set<Character> = [".", "!", "?", "…"]
        guard let last = flat.lastIndex(where: { ends.contains($0) }) else { return nil }
        let finished = flat[...last]
        let start = finished.dropLast().lastIndex(where: { ends.contains($0) }).map { finished.index(after: $0) } ?? finished.startIndex
        var sentence = finished[start...].trimmingCharacters(in: .whitespaces)
        guard sentence.count >= 8 else { return nil }
        let limit = 140
        if sentence.count > limit {
            let tail = sentence.suffix(limit)
            sentence = "…" + (tail.firstIndex(of: " ").map { tail[tail.index(after: $0)...] } ?? tail)
        }
        return sentence
    }
}
