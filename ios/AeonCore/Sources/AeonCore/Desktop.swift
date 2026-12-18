import Foundation

/// A session open in Claude Code on the Mac (the desktop app, a terminal) with
/// the aeon mod loaded. The phone works in such a session through the mod
/// instead of starting a second Claude in it.
public struct DesktopPresence: Codable, Sendable, Hashable {
    /// Where it is drawn: `desktop`, `terminal`, …
    public let surface: String?
    /// A turn is running.
    public let busy: Bool
    /// Its mod compacts the conversation for a phone; a mod of a session opened before it could
    /// stays as it was until Claude starts again. False from a daemon older than the field.
    public let compacts: Bool
    /// Its mode, model and effort, as its mod last read them; none from a mod or daemon of before.
    public let settings: DesktopSettings?
    /// Claude Code is compacting the conversation there since this moment, in ms since the epoch;
    /// none between compactions, and from a mod or daemon of before.
    public let compactingSinceMs: UInt64?
    /// Its mod puts a waiting message into the turn under way (`RemoteHost.sendMessageNow`): false
    /// from a mod, Claude Code or daemon older than that.
    public let steers: Bool
    /// The external Codex turn accepts requests at tool boundaries or is stopping.
    public let hookControl: String?
    /// What it waits on at the Mac, in Claude Code's words (`permission prompt`, `dialog open`, …);
    /// none while it waits on nothing there, or nothing tells.
    public let waitingFor: String?
    /// The messages the Mac holds for the session that Claude doesn't have yet, in the order they
    /// came; only in a subscription's `desktop_state`. None where the Mac doesn't hold them (an
    /// agent with a host of its own keeps its queue itself), and from a daemon of before.
    public let messages: [HeldMessage]?

    public init(surface: String?, busy: Bool, compacts: Bool = false, settings: DesktopSettings? = nil,
                compactingSinceMs: UInt64? = nil, steers: Bool = false, hookControl: String? = nil, waitingFor: String? = nil,
                messages: [HeldMessage]? = nil) {
        self.surface = surface
        self.busy = busy
        self.compacts = compacts
        self.settings = settings
        self.compactingSinceMs = compactingSinceMs
        self.steers = steers
        self.hookControl = hookControl
        self.waitingFor = waitingFor
        self.messages = messages
    }

    /// When the compaction under way began.
    public var compactingSince: Date? {
        compactingSinceMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    private enum CodingKeys: String, CodingKey {
        case surface, busy, compacts, settings, steers, messages
        case compactingSinceMs = "compacting_since"
        case hookControl = "hook_control"
        case waitingFor = "waiting_for"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        surface = try c.decodeIfPresent(String.self, forKey: .surface)
        busy = try c.decode(Bool.self, forKey: .busy)
        compacts = try c.decodeIfPresent(Bool.self, forKey: .compacts) ?? false
        settings = try c.decodeIfPresent(DesktopSettings.self, forKey: .settings)
        compactingSinceMs = try c.decodeIfPresent(UInt64.self, forKey: .compactingSinceMs)
        steers = try c.decodeIfPresent(Bool.self, forKey: .steers) ?? false
        hookControl = try c.decodeIfPresent(String.self, forKey: .hookControl)
        waitingFor = try c.decodeIfPresent(String.self, forKey: .waitingFor)
        messages = try c.decodeIfPresent([HeldMessage].self, forKey: .messages)
    }
}

/// A message the Mac holds for a session open there that Claude doesn't have yet: it waits for the
/// turn under way to end, or, sent now, for the tool calls running. Mirrors `HeldMessage` in
/// `proto/src/lib.rs`.
public struct HeldMessage: Codable, Sendable, Hashable {
    /// The id the client that wrote it gave it.
    public let id: String
    public let text: String
    /// Sent into the turn under way (`RemoteHost.sendMessageNow`): Claude reads it after the tool
    /// calls running, and it can no longer be changed or taken back.
    public let now: Bool
    /// When the Mac got it, in ms since the epoch.
    public let atMs: UInt64

    public init(id: String, text: String, now: Bool = false, atMs: UInt64) {
        self.id = id
        self.text = text
        self.now = now
        self.atMs = atMs
    }

    /// When the Mac got it.
    public var at: Date { Date(timeIntervalSince1970: TimeInterval(atMs) / 1000) }

    private enum CodingKeys: String, CodingKey {
        case id, text, now
        case atMs = "at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        now = try c.decodeIfPresent(Bool.self, forKey: .now) ?? false
        atMs = try c.decode(UInt64.self, forKey: .atMs)
    }
}

/// What a session open on the Mac runs with, as its mod read it: the desktop app's own menus, and
/// what a phone put over them. Mirrors `DesktopSettings` in `proto/src/lib.rs`.
public struct DesktopSettings: Codable, Sendable, Hashable {
    /// The permission mode (`default`, `acceptEdits`, `plan`, `auto`, `bypassPermissions`); none
    /// in a terminal, which doesn't tell.
    public let mode: String?
    /// The model the Mac runs it on (`claude-opus-5-5`).
    public let model: String?
    /// Its effort level there; none in a terminal, or for a model without effort.
    public let effort: String?
    /// The model a phone put over the Mac's.
    public let overrideModel: String?
    /// The effort a phone put over the Mac's.
    public let overrideEffort: String?
    /// Its mode can be lowered from a phone: a session of the desktop app; a terminal's can't.
    public let setsMode: Bool

    public init(mode: String? = nil, model: String? = nil, effort: String? = nil, overrideModel: String? = nil,
                overrideEffort: String? = nil, setsMode: Bool = false) {
        self.mode = mode
        self.model = model
        self.effort = effort
        self.overrideModel = overrideModel
        self.overrideEffort = overrideEffort
        self.setsMode = setsMode
    }

    /// A phone's model or effort stands in for the Mac's.
    public var isOverridden: Bool { overrideModel != nil || overrideEffort != nil }

    private enum CodingKeys: String, CodingKey {
        case mode, model, effort
        case overrideModel = "override_model"
        case overrideEffort = "override_effort"
        case setsMode = "sets_mode"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        overrideModel = try c.decodeIfPresent(String.self, forKey: .overrideModel)
        overrideEffort = try c.decodeIfPresent(String.self, forKey: .overrideEffort)
        setsMode = try c.decodeIfPresent(Bool.self, forKey: .setsMode) ?? false
    }
}

/// What a phone can do to a session open on the Mac. Mirrors `DesktopAction` in `proto/src/lib.rs`.
public enum DesktopAction: Encodable, Sendable {
    /// A message, submitted as if typed in that session. While Claude works there it waits on the
    /// Mac until the turn ends, and `id` (the phone's) takes it back or changes it meanwhile.
    case message(String, id: String? = nil)
    /// Stops the running turn.
    case interrupt
    /// Compacts the conversation, as `/compact` there does: only between turns. How it went comes
    /// on the session's subscription.
    case compact
    /// Puts the session in a lower permission mode at once, as its menu on the Mac would; a
    /// higher one the desktop app puts to the person at the Mac. Only where
    /// `DesktopSettings.setsMode`. A refusal comes on the subscription as `desktopRefused`.
    case setMode(String)
    /// Puts a model and effort over the Mac's for the session's requests from the next one on;
    /// neither takes them off. The Mac's menu goes on showing its own; `title` is what the mod
    /// shows over the prompt there.
    case override(model: String?, effort: String?, title: String?)

    private enum CodingKeys: String, CodingKey {
        case type, text, id, mode, model, effort, title
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text, let id):
            try container.encode("message", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(id, forKey: .id)
        case .interrupt:
            try container.encode("interrupt", forKey: .type)
        case .compact:
            try container.encode("compact", forKey: .type)
        case .setMode(let mode):
            try container.encode("set_mode", forKey: .type)
            try container.encode(mode, forKey: .mode)
        case .override(let model, let effort, let title):
            try container.encode("override", forKey: .type)
            try container.encodeIfPresent(model, forKey: .model)
            try container.encodeIfPresent(effort, forKey: .effort)
            try container.encodeIfPresent(title, forKey: .title)
        }
    }
}

/// How full a session's context window is, as Claude Code on the Mac measured it.
public struct ContextUsage: Sendable, Hashable {
    /// What Claude's last answer was given; none until the first answer after the session started
    /// or was compacted.
    public let tokens: Int?
    /// The model's context window.
    public let window: Int
    /// What fills it, as `/context` estimates it.
    public let parts: ContextParts?
    /// Where Claude compacts the conversation by itself, in tokens; none while it doesn't, or
    /// nothing tells.
    public let compactAt: Int?

    public init(tokens: Int?, window: Int, parts: ContextParts?, compactAt: Int? = nil) {
        self.tokens = tokens
        self.window = window
        self.parts = parts
        self.compactAt = compactAt
    }
}

/// What each of Claude's requests carries besides the conversation, in tokens, as the transcript
/// records it: any session has it, open on the Mac or not.
public struct ContextBase: Sendable, Hashable {
    /// The system prompt.
    public let system: Int
    /// The tool definitions given up front; those loaded on demand count as conversation.
    public let tools: Int

    public init(system: Int, tools: Int) {
        self.system = system
        self.tools = tools
    }
}

/// What fills a context window, in tokens, as `/context` estimates it.
public struct ContextParts: Codable, Sendable, Hashable {
    /// The system prompt and memory files (CLAUDE.md).
    public let system: Int
    /// Tool definitions: Claude Code's own, MCP servers', agents and skills listed.
    public let tools: Int
    /// The conversation.
    public let messages: Int

    public init(system: Int, tools: Int, messages: Int) {
        self.system = system
        self.tools = tools
        self.messages = messages
    }
}

/// Where Claude's decisions in the sessions open on the Mac go: its permissions, questions and
/// plans. The Mac keeps one for every phone. Mirrors `DecisionRoute` in `proto/src/lib.rs`.
public enum DecisionRoute: String, Codable, Sendable, CaseIterable {
    /// To a phone while it has the session open, and for half a minute after it leaves; otherwise
    /// to the Mac's own dialog.
    case whileOpen = "while_open"
    /// To the phones first, with a push when none has the session open; to the Mac's dialog after
    /// three minutes without an answer.
    case phone
    /// To the Mac's own dialog alone.
    case mac
}
