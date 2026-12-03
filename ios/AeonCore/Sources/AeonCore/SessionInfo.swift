import Foundation

/// A session of an agent on the Mac, as listed by `list_sessions`.
public struct SessionInfo: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    /// The agent's id (`AgentInfo.id`); none for the Mac's first, Claude Code.
    public let agent: String?
    public let project: String
    public let cwd: String?
    public let title: String?
    public let lastPrompt: String?
    public let gitBranch: String?
    public let entrypoint: String?
    public let updatedAtMs: UInt64
    public let sizeBytes: UInt64
    public let running: Bool
    /// Set while the session is open in Claude Code on the Mac with the aeon mod.
    public let desktop: DesktopPresence?
    /// When the turn Claude is in started, in ms since the epoch; none while idle.
    public let busySinceMs: UInt64?
    /// The last turn ended in an error and nothing was said since: its kind, as Claude Code names
    /// it (`rate_limit`, `server_error`, `authentication_failed`, …).
    public let lastError: String?
    /// In the Pinned section of Claude's desktop app on the Mac: its place among the section's rows
    /// there, from 0. Older daemons don't say.
    public let pinned: Int?
    /// The session (its id) it is shown under in the Pinned section: it was started from that
    /// pinned one.
    public let pinnedUnder: String?
    /// It has a row in the sidebar of Claude's desktop app on the Mac, so it can be pinned there or
    /// unpinned. Older daemons don't say.
    public let inSidebar: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, agent, project, cwd, title, running, entrypoint, desktop
        case lastPrompt = "last_prompt"
        case gitBranch = "git_branch"
        case updatedAtMs = "updated_at_ms"
        case sizeBytes = "size_bytes"
        case busySinceMs = "busy_since_ms"
        case lastError = "last_error"
        case pinned
        case pinnedUnder = "pinned_under"
        case inSidebar = "in_sidebar"
    }

    /// Pinned in the sidebar of Claude's desktop app on the Mac.
    public var isPinned: Bool {
        pinned != nil
    }

    /// Pinned in that sidebar itself, not only shown under a pinned session it was started from:
    /// what Unpin undoes.
    public var isPinnedItself: Bool {
        pinned != nil && pinnedUnder == nil
    }

    /// Can be pinned in that sidebar from here, or unpinned.
    public var canPin: Bool {
        inSidebar == true
    }

    /// When the turn Claude is in started.
    public var busySince: Date? {
        busySinceMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    public var updatedAt: Date {
        Date(timeIntervalSince1970: TimeInterval(updatedAtMs) / 1000)
    }

    /// Last path component of the working directory, e.g. `aeon`.
    public var folderName: String {
        guard let cwd else { return project }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }

    public var displayTitle: String {
        title ?? lastPrompt ?? folderName
    }
}

extension Array where Element == SessionInfo {
    /// How far each of these sessions, the Pinned section as shown, is indented: one step for each
    /// session above it that it was started from and that is shown too. One whose parent is
    /// elsewhere, or not loaded yet, stands at the left as a pin of its own.
    public func pinnedDepths() -> [String: Int] {
        let parents = Dictionary(map { ($0.id, $0.pinnedUnder) }, uniquingKeysWith: { first, _ in first })
        var depths: [String: Int] = [:]
        for session in self {
            var depth = 0
            var parent = session.pinnedUnder
            // A parent missing from the list ends the walk; the count ends a loop of them.
            while let id = parent, let next = parents[id], depth < count {
                depth += 1
                parent = next
            }
            depths[session.id] = depth
        }
        return depths
    }
}
