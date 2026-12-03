import Foundation

public enum TranscriptEvent: Sendable {
    /// The session's agent isn't running on the Mac, and the Mac is opening its app: the backlog
    /// comes once it is up. `agent` is its `AgentInfo.id`.
    case agentStarting(agent: String)
    /// One line of the session's transcript as the timeline has it, and as sent, for keeping.
    case record(TranscriptLine)
    /// The backlog is done; later entries are live. It began at `firstLine`.
    case caughtUp(nextLine: UInt64, firstLine: UInt64?)
    /// The session opened or closed in Claude on the Mac, or started or finished a turn there.
    case desktop(DesktopPresence?)
    /// Claude in the session open on the Mac waits for a permission; answer with `RemoteHost.desktop`.
    case permission(PermissionRequest)
    /// That permission is no longer waiting: answered somewhere, or abandoned.
    case permissionResolved(requestId: String)
    /// How full the context window is, as Claude on the Mac measured it after a turn.
    case context(ContextUsage)
    /// What Claude's requests carry besides the conversation: the system prompt and the tools.
    case contextBase(ContextBase)
    /// A compaction asked with `RemoteHost.desktop` ended; `error` says why nothing was compacted.
    case compacted(error: String?)
    /// A mode or a model asked with `RemoteHost.desktop` was not taken: why, in the desktop app's words.
    case desktopRefused(error: String)
}
