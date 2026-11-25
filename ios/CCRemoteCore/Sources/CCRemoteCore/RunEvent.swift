import Foundation

public enum RunEvent: Sendable {
    /// Claude Code started; for a new session this is the first time its id is known.
    case started(sessionId: String)
    /// A raw `stream-json` message from the CLI (assistant text, tool calls, `result`…).
    case claude(JSONValue)
    /// Claude waits for `RunChannel.decide(_:allow:)`.
    case permission(PermissionRequest)
    /// The Mac reported a problem (the run may still finish normally).
    case failure(String)
    case finished(sessionId: String?, exitCode: Int32?)
}
