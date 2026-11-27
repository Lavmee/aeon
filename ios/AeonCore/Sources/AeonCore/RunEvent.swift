import Foundation

public enum RunEvent: Sendable {
    /// Claude Code started; for a new session this is the first time its id is known.
    case started(sessionId: String)
    /// A raw `stream-json` message from the CLI (assistant text, tool calls, `result`…).
    case claude(JSONValue)
    /// Claude waits for `RunChannel.decide(_:allow:)`.
    case permission(PermissionRequest)
    /// A message sent with this id during the turn went to Claude as it ended: its turn follows
    /// the `result` this comes before, and the run goes on for it. An older Mac doesn't say.
    case messageSent(id: String)
    /// The Mac reported a problem (the run may still finish normally).
    case failure(String)
    case finished(sessionId: String?, exitCode: Int32?)
}
