import Foundation

/// Frames the Mac sends. Mirrors `Response` in `proto/src/lib.rs`.
public enum Response: Decodable, Sendable {
    case hello(daemonVersion: String, hostName: String, paired: Bool)
    case paired(hostName: String)
    /// A page of sessions; `more` when older ones follow.
    case sessions([SessionInfo], more: Bool)
    /// On a `watch_sessions` stream: sessions that changed, and those gone.
    case sessionsChanged([SessionInfo], removed: [String])
    /// A transcript line, parsed, and as the Mac sent it, for keeping.
    case entry(line: UInt64, entry: JSONValue, raw: Data)
    /// The backlog was sent; it began at `firstLine`.
    case caughtUp(nextLine: UInt64, firstLine: UInt64?)
    /// The subscription's limits as Claude last saw them (on a `watch_sessions` stream).
    case limits(AccountLimits)
    /// A `history` page was sent, from this line.
    case historyEnd(fromLine: UInt64)
    case claude(event: JSONValue)
    case permissionRequest(PermissionRequest)
    case runFinished(sessionId: String?, exitCode: Int32?)
    /// An `attach_run` reached the run, which started then (ms since the epoch); between turns
    /// Claude waits for a message or for its work in the background.
    case runAttached(startedAtMs: UInt64, inTurn: Bool)
    /// A message that waited for the turn to end went to Claude: its turn follows the `result`
    /// this comes before.
    case messageSent(id: String)
    /// Whether the session is open in Claude on the Mac and working (on a subscription).
    case desktopState(DesktopPresence?)
    /// How full the session's context window is, as Claude on the Mac measured it (on a
    /// subscription).
    case context(ContextUsage)
    /// What Claude's requests carry besides the conversation, as the transcript last recorded it
    /// (on a subscription, of any session).
    case contextBase(ContextBase)
    /// A `compact` asked of the Mac's Claude ended; `error` says why nothing was compacted.
    case compacted(error: String?)
    /// The Mac's Claude couldn't change the mode or the model as asked: why, in the desktop
    /// app's words (on a subscription).
    case desktopRefused(error: String)
    /// A permission request from a subscription or a run is no longer waiting.
    case permissionResolved(requestId: String)
    /// On a `watch_sessions` stream with decisions: those that began waiting since the last such
    /// frame, and those that no longer wait. The first has every one, even none.
    case decisions(waiting: [WaitingDecision], settled: [DecisionKey])
    /// One session a `search` found, with its messages that match.
    case searchHits(sessions: [SessionInfo], messages: [MessageHit])
    /// A `search` ended; `more` when sessions are left before `beforeMs`.
    case searchEnd(more: Bool, beforeMs: UInt64?)
    /// A `desktop` request was carried out.
    case done
    /// Where an `upload` put the file on the Mac.
    case uploaded(path: String)
    /// The slash commands of a `list_commands`, in Claude Code's order.
    case commands([SlashCommand])
    /// The models of a `list_models`, in Claude Code's order: its default first.
    case models([ModelOption])
    /// Where decisions of the sessions open on the Mac go now (`decision_route`).
    case decisionRoute(DecisionRoute)
    /// The picture of an `image` request: its type and bytes.
    case image(mediaType: String, data: Data)
    case claudeInventory(ClaudeInventory)
    case claudeFiles([ClaudeFile])
    case claudeWritten(written: Int, plugins: [PluginResult])
    case error(message: String)
    /// A frame type this version of the app does not know.
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey {
        case type, paired, sessions, line, entry, event, message, open, busy, surface, path, more, removed, commands, models
        case tokens, window, parts, error, system, tools, data, route
        case inventory, files, written, plugins, compacts, settings, id, waiting, settled, messages, steers
        case waitingFor = "waiting_for"
        case compactAt = "compact_at"
        case mediaType = "media_type"
        case requestId = "request_id"
        case daemonVersion = "daemon_version"
        case hostName = "host_name"
        case nextLine = "next_line"
        case firstLine = "first_line"
        case compactingSince = "compacting_since"
        case windows
        case observedAtMs = "observed_at_ms"
        case fromLine = "from_line"
        case sessionId = "session_id"
        case exitCode = "exit_code"
        case startedAtMs = "started_at_ms"
        case inTurn = "in_turn"
        case beforeMs = "before_ms"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(
                daemonVersion: try c.decode(String.self, forKey: .daemonVersion),
                hostName: try c.decode(String.self, forKey: .hostName),
                paired: try c.decode(Bool.self, forKey: .paired)
            )
        case "paired":
            self = .paired(hostName: try c.decode(String.self, forKey: .hostName))
        case "sessions":
            self = .sessions(try c.decode([SessionInfo].self, forKey: .sessions), more: try c.decodeIfPresent(Bool.self, forKey: .more) ?? false)
        case "sessions_changed":
            self = .sessionsChanged(
                try c.decode([SessionInfo].self, forKey: .sessions),
                removed: try c.decodeIfPresent([String].self, forKey: .removed) ?? []
            )
        case "entry":
            let entry = try c.decode(JSONValue.self, forKey: .entry)
            let raw = try JSONEncoder().encode(entry)
            self = .entry(line: try c.decode(UInt64.self, forKey: .line), entry: entry, raw: raw)
        case "caught_up":
            self = .caughtUp(nextLine: try c.decode(UInt64.self, forKey: .nextLine), firstLine: try c.decodeIfPresent(UInt64.self, forKey: .firstLine))
        case "limits":
            self = .limits(AccountLimits(
                windows: try c.decode([LimitWindow].self, forKey: .windows),
                observedAtMs: try c.decode(UInt64.self, forKey: .observedAtMs)
            ))
        case "history_end":
            self = .historyEnd(fromLine: try c.decode(UInt64.self, forKey: .fromLine))
        case "claude":
            self = .claude(event: try c.decode(JSONValue.self, forKey: .event))
        case "permission_request":
            self = .permissionRequest(try PermissionRequest(from: decoder))
        case "run_finished":
            self = .runFinished(
                sessionId: try c.decodeIfPresent(String.self, forKey: .sessionId),
                exitCode: try c.decodeIfPresent(Int32.self, forKey: .exitCode)
            )
        case "run_attached":
            self = .runAttached(startedAtMs: try c.decode(UInt64.self, forKey: .startedAtMs),
                                inTurn: try c.decodeIfPresent(Bool.self, forKey: .inTurn) ?? true)
        case "message_sent":
            self = .messageSent(id: try c.decode(String.self, forKey: .id))
        case "desktop_state":
            let isOpen = try c.decode(Bool.self, forKey: .open)
            self = .desktopState(isOpen
                ? DesktopPresence(surface: try c.decodeIfPresent(String.self, forKey: .surface), busy: try c.decode(Bool.self, forKey: .busy),
                                  compacts: try c.decodeIfPresent(Bool.self, forKey: .compacts) ?? false,
                                  settings: try c.decodeIfPresent(DesktopSettings.self, forKey: .settings),
                                  compactingSinceMs: try c.decodeIfPresent(UInt64.self, forKey: .compactingSince),
                                  steers: try c.decodeIfPresent(Bool.self, forKey: .steers) ?? false,
                                  waitingFor: try c.decodeIfPresent(String.self, forKey: .waitingFor))
                : nil)
        case "context":
            self = .context(ContextUsage(
                tokens: try c.decodeIfPresent(Int.self, forKey: .tokens),
                window: try c.decode(Int.self, forKey: .window),
                parts: try c.decodeIfPresent(ContextParts.self, forKey: .parts),
                compactAt: try c.decodeIfPresent(Int.self, forKey: .compactAt)
            ))
        case "context_base":
            self = .contextBase(ContextBase(
                system: try c.decode(Int.self, forKey: .system),
                tools: try c.decode(Int.self, forKey: .tools)
            ))
        case "compacted":
            self = .compacted(error: try c.decodeIfPresent(String.self, forKey: .error))
        case "desktop_refused":
            self = .desktopRefused(error: try c.decode(String.self, forKey: .error))
        case "permission_resolved":
            self = .permissionResolved(requestId: try c.decode(String.self, forKey: .requestId))
        case "decisions":
            self = .decisions(waiting: try c.decode([WaitingDecision].self, forKey: .waiting),
                              settled: try c.decodeIfPresent([DecisionKey].self, forKey: .settled) ?? [])
        case "search_hits":
            self = .searchHits(sessions: try c.decode([SessionInfo].self, forKey: .sessions),
                               messages: try c.decodeIfPresent([MessageHit].self, forKey: .messages) ?? [])
        case "search_end":
            self = .searchEnd(more: try c.decodeIfPresent(Bool.self, forKey: .more) ?? false,
                              beforeMs: try c.decodeIfPresent(UInt64.self, forKey: .beforeMs))
        case "done":
            self = .done
        case "uploaded":
            self = .uploaded(path: try c.decode(String.self, forKey: .path))
        case "commands":
            self = .commands(try c.decode([SlashCommand].self, forKey: .commands))
        case "models":
            self = .models(try c.decode([ModelOption].self, forKey: .models))
        case "decision_route":
            self = .decisionRoute(try c.decode(DecisionRoute.self, forKey: .route))
        case "image":
            self = .image(mediaType: try c.decode(String.self, forKey: .mediaType), data: try c.decode(Data.self, forKey: .data))
        case "claude_inventory":
            self = .claudeInventory(try c.decode(ClaudeInventory.self, forKey: .inventory))
        case "claude_files":
            self = .claudeFiles(try c.decode([ClaudeFile].self, forKey: .files))
        case "claude_written":
            self = .claudeWritten(written: try c.decode(Int.self, forKey: .written),
                                  plugins: try c.decodeIfPresent([PluginResult].self, forKey: .plugins) ?? [])
        case "error":
            self = .error(message: try c.decode(String.self, forKey: .message))
        default:
            self = .unknown(type: type)
        }
    }
}

extension Response {
    /// The Mac writes an entry as `{"type":"entry","line":N,"entry":<line>}`, the line as it is:
    /// read that way, it is parsed once and kept as sent, without decoding the frame around it.
    static func entry(fromFrame data: Data) -> Response? {
        let prefix = Array(#"{"type":"entry","line":"#.utf8)
        guard data.count > prefix.count + 12, data.starts(with: prefix) else { return nil }
        var index = data.startIndex + prefix.count
        var line: UInt64 = 0
        while index < data.endIndex, let digit = data[index].asciiDigit {
            line = line * 10 + UInt64(digit)
            index += 1
        }
        let marker = Array(#","entry":"#.utf8)
        guard data[index...].starts(with: marker) else { return nil }
        let start = index + marker.count
        // The frame ends with the closing brace of the frame, maybe a newline after it.
        var end = data.endIndex
        while end > start, data[end - 1] == UInt8(ascii: "\n") || data[end - 1] == UInt8(ascii: " ") {
            end -= 1
        }
        guard end > start, data[end - 1] == UInt8(ascii: "}") else { return nil }
        let raw = Data(data[start..<(end - 1)])
        guard let entry = try? JSONValue(json: raw) else { return nil }
        return .entry(line: line, entry: entry, raw: raw)
    }
}

private extension UInt8 {
    var asciiDigit: UInt8? {
        (48...57).contains(self) ? self - 48 : nil
    }
}
