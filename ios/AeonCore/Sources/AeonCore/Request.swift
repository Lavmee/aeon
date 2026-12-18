import Foundation

/// A move relative to another pinned chat. A nil neighbor means the end of the list.
public struct PinPosition: Encodable, Sendable, Equatable {
    public let before: String?

    public init(before: String?) {
        self.before = before
    }
}

/// First frame of every stream. Mirrors `Request` in `proto/src/lib.rs`.
public enum Request: Encodable, Sendable {
    case hello
    /// `kind`: what the app is (`mac`); a phone says nothing.
    case pair(token: String, deviceName: String, kind: String? = nil)
    case listSessions(limit: Int?, beforeMs: UInt64?)
    /// With `decisions`, every decision Claude waits on too, without watching the sessions.
    case watchSessions(limit: Int?, decisions: Bool = false)
    case history(sessionId: String, beforeLine: UInt64, limit: UInt64)
    /// `watch` false: the stream doesn't watch the session until it says so (`SubscribeInput`).
    case subscribe(sessionId: String, fromLine: UInt64?, tail: UInt64?, watch: Bool? = nil)
    case run(RunRequest)
    /// Takes over the run the Mac has in the session, as the stream it began on.
    case attachRun(sessionId: String)
    /// Starts a session of an agent with a host of its own in `cwd` with a first message; Claude's
    /// start with `run`.
    case start(agent: String, cwd: String, text: String, id: String?, mode: String?, model: String?, effort: String?)
    case desktop(sessionId: String, action: DesktopAction)
    /// A position moves an existing pin. Without it, pinning twice keeps the order.
    case pin(sessionId: String, pinned: Bool, position: PinPosition? = nil)
    /// Sessions and messages with these words; with `sessionId`, in that session only.
    case search(query: String, limit: Int?, beforeMs: UInt64?, sessionId: String?)
    /// Input for the Mac's run in the session without taking it over.
    case runInput(sessionId: String, input: RunInput)
    /// Answers a decision the session waits on, wherever it waits.
    case reply(sessionId: String, requestId: String, reply: Reply)
    /// Puts a file on the Mac, for a message to name as `[Attached: <path>]`.
    case upload(name: String, data: Data)
    /// The agents the Mac serves sessions of, with their permission modes.
    case listAgents
    /// Opens a folder on the paired computer. A missing path opens its home folder.
    case listFolders(path: String?)
    /// The slash commands a session of `agent` (none: the Mac's first) in `cwd` can run.
    case listCommands(cwd: String, agent: String?)
    /// The models a run of `agent` (none: the Mac's first) can start with, as it lists them.
    case listModels(agent: String?)
    /// Where this phone takes push notifications; none stops them.
    case setPush(PushTarget?)
    /// A push to this phone, to show that pushes reach it.
    case testPush
    /// Where decisions of the sessions open on the Mac go, after setting it to `set`.
    case decisionRoute(set: DecisionRoute?)
    /// Where the daemon stands with updating itself, after setting how it updates to `mode`,
    /// checking for a release now, or installing a newer one once it runs nothing.
    case update(mode: UpdateMode?, check: Bool, install: Bool)
    /// One picture with its bytes: transcript lines come without them.
    case image(ImageSource)
    /// Takes back a message that waits for the session's turn to end.
    case withdrawMessage(sessionId: String, id: String)
    /// Other words for a message that waits for the session's turn to end.
    case editMessage(sessionId: String, id: String, text: String)
    /// A message that waits for the turn to end, into the turn under way instead: only in a session
    /// on the Mac whose mod `steers` (`DesktopPresence.steers`).
    case sendMessageNow(sessionId: String, id: String)
    /// What Claude Code keeps there that may go to another machine.
    case claudeInventory
    /// Files of the inventory with their bytes.
    case claudeRead(paths: [String])
    /// Files of another machine's inventory, settings to set and mods to install there.
    case claudeWrite(files: [ClaudeFile], settings: [String: JSONValue], plugins: [PluginInstall])

    private enum CodingKeys: String, CodingKey {
        case type, token, limit, tail, prompt, cwd, model, thinking, effort, fast, action, name, data, target, source, kind
        case path, paths, files, settings, plugins, id, text, rejoins, watch, decisions, input, query, set, pinned, timeline, reply, events
        case agent, mode, check, install, position
        case requestId = "request_id"
        case deviceName = "device_name"
        case sessionId = "session_id"
        case fromLine = "from_line"
        case permissionMode = "permission_mode"
        case beforeMs = "before_ms"
        case beforeLine = "before_line"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello:
            try container.encode("hello", forKey: .type)
        case .pair(let token, let deviceName, let kind):
            try container.encode("pair", forKey: .type)
            try container.encode(token, forKey: .token)
            try container.encode(deviceName, forKey: .deviceName)
            try container.encodeIfPresent(kind, forKey: .kind)
        case .listSessions(let limit, let beforeMs):
            try container.encode("list_sessions", forKey: .type)
            try container.encodeIfPresent(limit, forKey: .limit)
            try container.encodeIfPresent(beforeMs, forKey: .beforeMs)
        case .watchSessions(let limit, let decisions):
            try container.encode("watch_sessions", forKey: .type)
            try container.encodeIfPresent(limit, forKey: .limit)
            if decisions { try container.encode(true, forKey: .decisions) }
        case .history(let sessionId, let beforeLine, let limit):
            try container.encode("history", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(beforeLine, forKey: .beforeLine)
            try container.encode(limit, forKey: .limit)
            try container.encode(true, forKey: .timeline)
        case .subscribe(let sessionId, let fromLine, let tail, let watch):
            try container.encode("subscribe", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encodeIfPresent(fromLine, forKey: .fromLine)
            try container.encodeIfPresent(tail, forKey: .tail)
            try container.encodeIfPresent(watch, forKey: .watch)
            try container.encode(true, forKey: .timeline)
        case .run(let run):
            try container.encode("run", forKey: .type)
            try container.encodeIfPresent(run.sessionId, forKey: .sessionId)
            try container.encodeIfPresent(run.cwd, forKey: .cwd)
            try container.encode(run.prompt, forKey: .prompt)
            try container.encodeIfPresent(run.permissionMode, forKey: .permissionMode)
            try container.encodeIfPresent(run.model, forKey: .model)
            try container.encodeIfPresent(run.thinking, forKey: .thinking)
            try container.encodeIfPresent(run.effort, forKey: .effort)
            try container.encodeIfPresent(run.fast, forKey: .fast)
            // A run whose stream is lost this app takes over again (`attachRun`).
            try container.encode(true, forKey: .rejoins)
            try container.encode(true, forKey: .events)
        case .attachRun(let sessionId):
            try container.encode("attach_run", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(true, forKey: .events)
        case .start(let agent, let cwd, let text, let id, let mode, let model, let effort):
            try container.encode("start", forKey: .type)
            try container.encode(agent, forKey: .agent)
            try container.encode(cwd, forKey: .cwd)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(id, forKey: .id)
            try container.encodeIfPresent(mode, forKey: .mode)
            try container.encodeIfPresent(model, forKey: .model)
            try container.encodeIfPresent(effort, forKey: .effort)
        case .desktop(let sessionId, let action):
            try container.encode("desktop", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(action, forKey: .action)
        case .pin(let sessionId, let pinned, let position):
            try container.encode("pin", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(pinned, forKey: .pinned)
            try container.encodeIfPresent(position, forKey: .position)
        case .search(let query, let limit, let beforeMs, let sessionId):
            try container.encode("search", forKey: .type)
            try container.encode(query, forKey: .query)
            try container.encodeIfPresent(limit, forKey: .limit)
            try container.encodeIfPresent(beforeMs, forKey: .beforeMs)
            try container.encodeIfPresent(sessionId, forKey: .sessionId)
        case .runInput(let sessionId, let input):
            try container.encode("run_input", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(input, forKey: .input)
        case .reply(let sessionId, let requestId, let reply):
            try container.encode("reply", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(reply, forKey: .reply)
        case .upload(let name, let data):
            try container.encode("upload", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(data.base64EncodedString(), forKey: .data)
        case .listAgents:
            try container.encode("list_agents", forKey: .type)
        case .listFolders(let path):
            try container.encode("list_folders", forKey: .type)
            try container.encodeIfPresent(path, forKey: .path)
        case .listCommands(let cwd, let agent):
            try container.encode("list_commands", forKey: .type)
            try container.encode(cwd, forKey: .cwd)
            try container.encodeIfPresent(agent, forKey: .agent)
        case .listModels(let agent):
            try container.encode("list_models", forKey: .type)
            try container.encodeIfPresent(agent, forKey: .agent)
        case .setPush(let target):
            try container.encode("set_push", forKey: .type)
            try container.encodeIfPresent(target, forKey: .target)
        case .testPush:
            try container.encode("test_push", forKey: .type)
        case .decisionRoute(let route):
            try container.encode("decision_route", forKey: .type)
            try container.encodeIfPresent(route, forKey: .set)
        case .update(let mode, let check, let install):
            try container.encode("update", forKey: .type)
            try container.encodeIfPresent(mode, forKey: .mode)
            if check { try container.encode(true, forKey: .check) }
            if install { try container.encode(true, forKey: .install) }
        case .image(let source):
            try container.encode("image", forKey: .type)
            try container.encode(source, forKey: .source)
        case .withdrawMessage(let sessionId, let id):
            try container.encode("withdraw_message", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(id, forKey: .id)
        case .editMessage(let sessionId, let id, let text):
            try container.encode("edit_message", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(id, forKey: .id)
            try container.encode(text, forKey: .text)
        case .sendMessageNow(let sessionId, let id):
            try container.encode("send_message_now", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(id, forKey: .id)
        case .claudeInventory:
            try container.encode("claude_inventory", forKey: .type)
        case .claudeRead(let paths):
            try container.encode("claude_read", forKey: .type)
            try container.encode(paths, forKey: .paths)
        case .claudeWrite(let files, let settings, let plugins):
            try container.encode("claude_write", forKey: .type)
            if !files.isEmpty { try container.encode(files, forKey: .files) }
            if !settings.isEmpty { try container.encode(settings, forKey: .settings) }
            if !plugins.isEmpty { try container.encode(plugins, forKey: .plugins) }
        }
    }
}

/// Frames a client sends on an open `subscribe` stream. Mirrors `SubscribeInput` in
/// `proto/src/lib.rs`; an older Mac ignores them.
enum SubscribeInput: Encodable, Sendable {
    /// The stream watches the session from now on, or no longer does.
    case watch(Bool)

    private enum CodingKeys: String, CodingKey {
        case type, on
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .watch(let on):
            try container.encode("watch", forKey: .type)
            try container.encode(on, forKey: .on)
        }
    }
}
