import Foundation

/// First frame of every stream. Mirrors `Request` in `proto/src/lib.rs`.
public enum Request: Encodable, Sendable {
    case hello
    case pair(token: String, deviceName: String)
    case listSessions(limit: Int?, beforeMs: UInt64?)
    case watchSessions(limit: Int?)
    case history(sessionId: String, beforeLine: UInt64, limit: UInt64)
    case subscribe(sessionId: String, fromLine: UInt64?, tail: UInt64?)
    case run(RunRequest)
    case desktop(sessionId: String, action: DesktopAction)
    /// Puts a file on the Mac, for a message to name as `[Attached: <path>]`.
    case upload(name: String, data: Data)
    /// The slash commands a session in `cwd` can run.
    case listCommands(cwd: String)
    /// Where this phone takes push notifications; none stops them.
    case setPush(PushTarget?)
    /// A push to this phone, to show that pushes reach it.
    case testPush
    /// One picture with its bytes: transcript lines come without them.
    case image(ImageSource)

    private enum CodingKeys: String, CodingKey {
        case type, token, limit, tail, prompt, cwd, model, thinking, action, name, data, target, source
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
        case .pair(let token, let deviceName):
            try container.encode("pair", forKey: .type)
            try container.encode(token, forKey: .token)
            try container.encode(deviceName, forKey: .deviceName)
        case .listSessions(let limit, let beforeMs):
            try container.encode("list_sessions", forKey: .type)
            try container.encodeIfPresent(limit, forKey: .limit)
            try container.encodeIfPresent(beforeMs, forKey: .beforeMs)
        case .watchSessions(let limit):
            try container.encode("watch_sessions", forKey: .type)
            try container.encodeIfPresent(limit, forKey: .limit)
        case .history(let sessionId, let beforeLine, let limit):
            try container.encode("history", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(beforeLine, forKey: .beforeLine)
            try container.encode(limit, forKey: .limit)
        case .subscribe(let sessionId, let fromLine, let tail):
            try container.encode("subscribe", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encodeIfPresent(fromLine, forKey: .fromLine)
            try container.encodeIfPresent(tail, forKey: .tail)
        case .run(let run):
            try container.encode("run", forKey: .type)
            try container.encodeIfPresent(run.sessionId, forKey: .sessionId)
            try container.encodeIfPresent(run.cwd, forKey: .cwd)
            try container.encode(run.prompt, forKey: .prompt)
            try container.encodeIfPresent(run.permissionMode?.rawValue, forKey: .permissionMode)
            try container.encodeIfPresent(run.model, forKey: .model)
            try container.encodeIfPresent(run.thinking, forKey: .thinking)
        case .desktop(let sessionId, let action):
            try container.encode("desktop", forKey: .type)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(action, forKey: .action)
        case .upload(let name, let data):
            try container.encode("upload", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(data.base64EncodedString(), forKey: .data)
        case .listCommands(let cwd):
            try container.encode("list_commands", forKey: .type)
            try container.encode(cwd, forKey: .cwd)
        case .setPush(let target):
            try container.encode("set_push", forKey: .type)
            try container.encodeIfPresent(target, forKey: .target)
        case .testPush:
            try container.encode("test_push", forKey: .type)
        case .image(let source):
            try container.encode("image", forKey: .type)
            try container.encode(source, forKey: .source)
        }
    }
}
