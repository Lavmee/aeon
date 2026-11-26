import Foundation

/// A Claude Code session on the Mac, as listed by `list_sessions`.
public struct SessionInfo: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let project: String
    public let cwd: String?
    public let title: String?
    public let lastPrompt: String?
    public let gitBranch: String?
    public let entrypoint: String?
    public let updatedAtMs: UInt64
    public let sizeBytes: UInt64
    public let running: Bool
    /// Set while the session is open in Claude Code on the Mac with the cc-remote mod.
    public let desktop: DesktopPresence?
    /// When the turn Claude is in started, in ms since the epoch; none while idle.
    public let busySinceMs: UInt64?
    /// The last turn ended in an error and nothing was said since: its kind, as Claude Code names
    /// it (`rate_limit`, `server_error`, `authentication_failed`, …).
    public let lastError: String?
    /// Pinned in the sidebar of Claude's desktop app on the Mac: its place among the pinned there,
    /// from 0, as arranged there. Older daemons don't say.
    public let pinned: Int?

    private enum CodingKeys: String, CodingKey {
        case id, project, cwd, title, running, entrypoint, desktop
        case lastPrompt = "last_prompt"
        case gitBranch = "git_branch"
        case updatedAtMs = "updated_at_ms"
        case sizeBytes = "size_bytes"
        case busySinceMs = "busy_since_ms"
        case lastError = "last_error"
        case pinned
    }

    /// Pinned in the sidebar of Claude's desktop app on the Mac.
    public var isPinned: Bool {
        pinned != nil
    }

    /// When the turn Claude is in started.
    public var busySince: Date? {
        busySinceMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    public var updatedAt: Date {
        Date(timeIntervalSince1970: TimeInterval(updatedAtMs) / 1000)
    }

    /// Last path component of the working directory, e.g. `cc-remote`.
    public var folderName: String {
        guard let cwd else { return project }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }

    public var displayTitle: String {
        title ?? lastPrompt ?? folderName
    }
}
