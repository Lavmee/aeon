import AeonFFI
import Foundation

/// A paired Mac.
public final class RemoteHost: Sendable {
    public let hostId: String
    private let client: RemoteClient

    init(client: RemoteClient, hostId: String) {
        self.client = client
        self.hostId = hostId
    }

    func open(_ request: Request) async throws -> FrameStream {
        // Unescaped slashes: an upload's base64 has thousands, and escaped ones cost the Mac.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let json = String(decoding: try encoder.encode(request), as: UTF8.self)
        do {
            return FrameStream(try await client.open(hostId: hostId, requestJson: json))
        } catch {
            throw RemoteError.wrap(error)
        }
    }

    public func hello() async throws -> HostInfo {
        let stream = try await open(.hello)
        defer { stream.cancel() }
        switch try await stream.next() {
        case .hello(let version, let name, let paired):
            return HostInfo(name: name, daemonVersion: version, paired: paired)
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// A page of sessions, newest first; with `beforeMs`, those that changed before then.
    public func listSessions(limit: Int = 50, beforeMs: UInt64? = nil) async throws -> SessionPage {
        let stream = try await open(.listSessions(limit: limit, beforeMs: beforeMs))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .sessions(let sessions, let more): return SessionPage(sessions: sessions, more: more)
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Transcript entries from `fromLine`, or the last `tail` lines, then live
    /// ones as Claude writes them. Ends when the consumer stops iterating.
    ///
    /// The subscription watches the session (its decisions come to clients rather than Claude's
    /// window on the Mac) unless `watching` is given: then it starts not watching and follows what
    /// that stream says, as a desktop window does while it is in front. An older Mac ignores it
    /// and watches.
    public func subscribe(sessionId: String, fromLine: UInt64? = nil, tail: UInt64? = nil,
                          watching: AsyncStream<Bool>? = nil) -> AsyncThrowingStream<TranscriptEvent, any Error> {
        let request = Request.subscribe(sessionId: sessionId, fromLine: fromLine, tail: tail,
                                        watch: watching == nil ? nil : false)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let stream = try await self.open(request)
                    let says = watching.map { watching in
                        Task {
                            for await on in watching {
                                try? await stream.send(SubscribeInput.watch(on))
                            }
                        }
                    }
                    defer { says?.cancel() }
                    try await withTaskCancellationHandler {
                        while let frame = try await stream.next() {
                            switch frame {
                            case .agentStarting(let agent): continuation.yield(.agentStarting(agent: agent))
                            case .record(let line): continuation.yield(.record(line))
                            // A Mac from before the timeline sends lines this app can't read.
                            case .entry: throw RemoteError.outdated
                            case .caughtUp(let next, let first): continuation.yield(.caughtUp(nextLine: next, firstLine: first))
                            case .desktopState(let presence): continuation.yield(.desktop(presence))
                            case .permissionRequest(let request): continuation.yield(.permission(request))
                            case .permissionResolved(let id): continuation.yield(.permissionResolved(requestId: id))
                            case .context(let usage): continuation.yield(.context(usage))
                            case .contextBase(let base): continuation.yield(.contextBase(base))
                            case .compacted(let error): continuation.yield(.compacted(error: error))
                            case .desktopRefused(let error): continuation.yield(.desktopRefused(error: error))
                            case .error(let message): throw RemoteError(message)
                            default: break
                            }
                        }
                    } onCancel: {
                        stream.cancel()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The newest `limit` sessions, then each one that changes, until the consumer stops: a list
    /// that stays current without asking again. With `decisions`, also what Claude waits on in
    /// any session (`.decisions`), without watching them; an older Mac never tells it.
    public func watchSessions(limit: Int = 50, decisions: Bool = false) -> AsyncThrowingStream<SessionListEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let stream = try await self.open(.watchSessions(limit: limit, decisions: decisions))
                    try await withTaskCancellationHandler {
                        while let frame = try await stream.next() {
                            switch frame {
                            case .sessions(let sessions, let more): continuation.yield(.page(SessionPage(sessions: sessions, more: more)))
                            case .sessionsChanged(let sessions, let removed): continuation.yield(.changed(sessions, removed: removed))
                            case .limits(let limits): continuation.yield(.limits(limits))
                            case .decisions(let waiting, let settled): continuation.yield(.decisions(waiting: waiting, settled: settled))
                            case .error(let message): throw RemoteError(message)
                            default: break
                            }
                        }
                    } onCancel: {
                        stream.cancel()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The transcript lines before `beforeLine`, at most `limit` of them: an older page of a
    /// session. `fromLine` is where the page starts; 0 is the session's start.
    public func history(sessionId: String, beforeLine: UInt64, limit: UInt64 = 500) async throws -> HistoryPage {
        let stream = try await open(.history(sessionId: sessionId, beforeLine: beforeLine, limit: limit))
        defer { stream.cancel() }
        var lines: [TranscriptLine] = []
        while let frame = try await stream.next() {
            switch frame {
            case .record(let line): lines.append(line)
            case .entry: throw RemoteError.outdated
            case .historyEnd(let from): return HistoryPage(lines: lines, fromLine: from)
            case .error(let message): throw RemoteError(message)
            default: break
            }
        }
        throw RemoteError("The host closed the history before its end")
    }

    /// Acts on a session open in Claude on the Mac, through the aeon mod in it.
    public func desktop(sessionId: String, _ action: DesktopAction) async throws {
        let stream = try await open(.desktop(sessionId: sessionId, action: action))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .done: return
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Pins or unpins a session in its desktop sidebar, or moves a pinned Codex chat.
    public func pin(sessionId: String, pinned: Bool, position: PinPosition? = nil) async throws {
        try await done(.pin(sessionId: sessionId, pinned: pinned, position: position))
    }

    /// Sessions and messages with the words, the newest sessions first, as the Mac finds them;
    /// stopping the iteration stops the search there. An older Mac, which can't search, throws
    /// `outdated`: then only the list at hand can be filtered.
    public func search(_ query: String, limit: Int? = nil, beforeMs: UInt64? = nil,
                       sessionId: String? = nil) -> AsyncThrowingStream<SearchEvent, any Error> {
        let request = Request.search(query: query, limit: limit, beforeMs: beforeMs, sessionId: sessionId)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let stream = try await self.open(request)
                    try await withTaskCancellationHandler {
                        var answered = false
                        while let frame = try await stream.next() {
                            answered = true
                            switch frame {
                            case .searchHits(let sessions, let messages):
                                for session in sessions {
                                    continuation.yield(.hits(session, messages.filter { $0.sessionId == session.id }))
                                }
                            case .searchEnd(let more, let beforeMs):
                                continuation.yield(.end(more: more, beforeMs: beforeMs))
                                continuation.finish()
                                return
                            case .error(let message): throw RemoteError(message)
                            default: break
                            }
                        }
                        // An older Mac closes the stream on a request it doesn't know.
                        if !answered { throw RemoteError.outdated }
                    } onCancel: {
                        stream.cancel()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Answers a decision the session waits on with one of the replies its `ask` offers, wherever
    /// it waits: in a session open on the Mac, or in the Mac's own run, followed by this client or
    /// another; the one that follows it hears it was answered. Throws when it no longer waits, and
    /// `outdated` from a Mac from before replies.
    public func reply(_ reply: Reply, to requestId: String, in sessionId: String) async throws {
        try await done(.reply(sessionId: sessionId, requestId: requestId, reply: reply))
    }

    /// Answers a decision from the list of what waits (`watchSessions` with `decisions`).
    public func reply(_ reply: Reply, to decision: WaitingDecision) async throws {
        try await self.reply(reply, to: decision.request.requestId, in: decision.sessionId)
    }

    /// Puts a file on the Mac and returns where it is, for a message to name on a line of its
    /// own as `[Attached: <path>]`: Claude reads it from there, images and PDFs included.
    public func upload(name: String, data: Data) async throws -> String {
        let stream = try await open(.upload(name: name, data: data))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .uploaded(let path): return path
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Starts a session of an agent with a host of its own (one `agents()` gives besides the first)
    /// in `cwd` with a first message, `id` the app's own for it: the session's id, to follow with
    /// `subscribe` and drive with `desktop`. Throws `RemoteError.outdated` for a Mac from before
    /// such agents.
    public func start(agent: String, cwd: String, text: String, id: String? = nil, mode: String? = nil,
                      model: String? = nil, effort: String? = nil) async throws -> String {
        let request = Request.start(agent: agent, cwd: cwd, text: text, id: id, mode: mode, model: model,
                                    effort: effort)
        let stream = try await open(request)
        defer { stream.cancel() }
        switch try await stream.next() {
        case .started(let sessionId): return sessionId
        case .error(let message): throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// The agents the Mac serves sessions of, with their permission modes: the first is the one a
    /// session without `agent` is of. Throws `RemoteError.outdated` for a Mac from before agents.
    public func agents() async throws -> [AgentInfo] {
        let stream = try await open(.listAgents)
        defer { stream.cancel() }
        switch try await stream.next() {
        case .agents(let agents): return agents
        case .error(let message): throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// The absolute path and immediate subfolders on the paired computer, starting at home.
    public func folders(at path: String?) async throws -> (path: String, folders: [String]) {
        switch try await ask(.listFolders(path: path)) {
        case .folders(let path, let folders): return (path, folders)
        case .error(let message): throw RemoteError(message)
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// The slash commands a session of `agent` (none: the Mac's first) in `cwd` can run, as the
    /// agent on the Mac last listed them; none from a Mac that hasn't seen any yet, and from an
    /// older one that doesn't tell.
    public func commands(cwd: String, agent: String? = nil) async throws -> [SlashCommand] {
        let stream = try await open(.listCommands(cwd: cwd, agent: agent))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .commands(let commands): return commands
        case .error(let message): throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil: return []
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// The models a run of `agent` (none: the Mac's first) can start with, as the agent on the Mac
    /// lists them; none from an older Mac that doesn't tell.
    public func models(agent: String? = nil) async throws -> [ModelOption] {
        let stream = try await open(.listModels(agent: agent))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .models(let models): return models
        case .error(let message): throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil: return []
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Takes back a message that still waits for the turn to end; throws once Claude has it.
    public func withdrawMessage(sessionId: String, id: String) async throws {
        try await done(.withdrawMessage(sessionId: sessionId, id: id))
    }

    /// Other words for a message that still waits for the turn to end; throws once Claude has it.
    public func editMessage(sessionId: String, id: String, text: String) async throws {
        try await done(.editMessage(sessionId: sessionId, id: id, text: text))
    }

    /// Sends a message that still waits for the turn to end into the turn under way, in a session
    /// on the Mac whose mod `steers`; throws once Claude has it, or where it can't go so.
    public func sendMessageNow(sessionId: String, id: String) async throws {
        try await done(.sendMessageNow(sessionId: sessionId, id: id))
    }

    private func done(_ request: Request) async throws {
        switch try await ask(request) {
        case .done: return
        case .error(let message): throw RemoteError(message)
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// What Claude Code keeps there that may go to another machine.
    public func claudeInventory() async throws -> ClaudeInventory {
        switch try await ask(.claudeInventory) {
        case .claudeInventory(let inventory): return inventory
        case .error(let message): throw RemoteError(message)
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    public func claudeRead(_ paths: [String]) async throws -> [ClaudeFile] {
        switch try await ask(.claudeRead(paths: paths)) {
        case .claudeFiles(let files): return files
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Puts files there, sets settings and installs mods; how each mod went.
    public func claudeWrite(files: [ClaudeFile], settings: [String: JSONValue], plugins: [PluginInstall]) async throws -> [PluginResult] {
        switch try await ask(.claudeWrite(files: files, settings: settings, plugins: plugins)) {
        case .claudeWritten(_, let results): return results
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// One request, its first answer; none when the stream closed without one, as an older
    /// daemon closes it on a request it doesn't know.
    private func ask(_ request: Request) async throws -> Response? {
        let stream = try await open(request)
        defer { stream.cancel() }
        return try await stream.next()
    }

    /// A picture's bytes, from its place on the Mac.
    public func image(_ source: ImageSource) async throws -> Data {
        let stream = try await open(.image(source))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .image(_, let data): return data
        case .error(let message): throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Tells the Mac where this phone takes push notifications, or that it takes none.
    public func setPush(_ target: PushTarget?) async throws {
        try await expectDone(.setPush(target))
    }

    /// Asks the Mac for a push to this phone; throws why it couldn't send one.
    public func testPush() async throws {
        try await expectDone(.testPush)
    }

    /// Where decisions of the sessions open on the Mac go, after setting it to `set` for every
    /// phone; throws `RemoteError.outdated` from a Mac too old to say.
    public func decisionRoute(set: DecisionRoute? = nil) async throws -> DecisionRoute {
        switch try await ask(.decisionRoute(set: set)) {
        case .decisionRoute(let route): return route
        case .error(let message): throw RemoteError(message)
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Where the daemon stands with updating itself, after setting how it updates to `mode`,
    /// asking GitHub now (`check`), or installing a newer release once it runs nothing (`install`,
    /// which checks first); throws `RemoteError.outdated` from a daemon too old to say.
    public func update(mode: UpdateMode? = nil, check: Bool = false, install: Bool = false) async throws -> UpdateState {
        switch try await ask(.update(mode: mode, check: check, install: install)) {
        case .update(let state): return state
        case .error(let message): throw RemoteError(message)
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    private func expectDone(_ request: Request) async throws {
        let stream = try await open(request)
        defer { stream.cancel() }
        switch try await stream.next() {
        case .done: return
        case .error(let message): throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil: throw RemoteError.outdated
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Starts Claude Code on the Mac. Read `RunChannel.events()` until it ends.
    public func run(_ request: RunRequest) async throws -> RunChannel {
        RunChannel(stream: try await open(.run(request)))
    }

    /// Takes over the run the Mac has in the session, when one goes on there: one this phone lost
    /// with the connection while the app was in the background, or started before it was closed.
    /// Its events go on from here, the permission requests Claude still waits on first; the stream
    /// the run had ends. `nil` when nothing runs there; an older Mac, which can't, throws.
    public func attachRun(sessionId: String) async throws -> AttachedRun? {
        let stream = try await open(.attachRun(sessionId: sessionId))
        let first: Response?
        do {
            first = try await stream.next()
        } catch {
            stream.cancel()
            throw error
        }
        switch first {
        case .runAttached(let startedAtMs, let inTurn):
            let startedAt = Date(timeIntervalSince1970: TimeInterval(startedAtMs) / 1000)
            return AttachedRun(channel: RunChannel(stream: stream), startedAt: startedAt, inTurn: inTurn)
        case .runFinished:
            stream.cancel()
            return nil
        case .error(let message):
            stream.cancel()
            throw RemoteError(message)
        // An older Mac closes the stream on a request it doesn't know.
        case nil:
            throw RemoteError.outdated
        default:
            stream.cancel()
            throw RemoteError("Unexpected answer from the host")
        }
    }
}

/// A run the Mac was in the middle of, taken over by this phone.
public struct AttachedRun: Sendable {
    public let channel: RunChannel
    /// When Claude started on it.
    public let startedAt: Date
    /// Claude is in a turn; between turns it waits for a message, or for its work in the background
    /// to end (the run's events tell which work, after this).
    public let inTurn: Bool
}

/// A page of the session list.
public struct SessionPage: Sendable {
    public let sessions: [SessionInfo]
    /// Older sessions follow: ask with `beforeMs` the oldest one's `updatedAtMs`.
    public let more: Bool
}

/// What a watched session list says.
public enum SessionListEvent: Sendable {
    /// The newest sessions, first thing.
    case page(SessionPage)
    /// Sessions that changed since, and the ids of those gone.
    case changed([SessionInfo], removed: [String])
    /// The subscription's limits, when the stream opens and whenever a figure moves.
    case limits(AccountLimits)
    /// Decisions that began waiting, and those that no longer wait (asked for with `decisions`).
    case decisions(waiting: [WaitingDecision], settled: [DecisionKey])
}

/// One transcript line as the timeline has it, and as the Mac sent it, for keeping.
public struct TranscriptLine: Sendable {
    public let record: TimelineRecord
    /// The frame it came in; empty when it came another way.
    public let raw: Data

    public var line: UInt64 { record.line }

    public init(record: TimelineRecord, raw: Data) {
        self.record = record
        self.raw = raw
    }
}

/// An older page of a transcript.
public struct HistoryPage: Sendable {
    public let lines: [TranscriptLine]
    /// Where the page starts; 0 is the session's start.
    public let fromLine: UInt64
}
