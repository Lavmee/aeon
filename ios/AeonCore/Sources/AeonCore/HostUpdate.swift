import Foundation

/// How the daemon updates itself from the project's releases on GitHub. Mirrors `UpdateMode` in
/// `proto/src/lib.rs`.
public enum UpdateMode: String, Codable, Sendable, CaseIterable {
    /// Checks every six hours and installs a newer release once it runs nothing.
    case auto
    /// Checks every six hours; installs only when asked.
    case check
    /// Doesn't ask GitHub by itself: checks and installs only when asked.
    case off
}

/// Where the daemon stands with updating itself (`update`). Mirrors `UpdateState` in
/// `proto/src/lib.rs`.
public struct UpdateState: Codable, Sendable, Hashable {
    /// The daemon's own version.
    public var current: String
    public var mode: UpdateMode
    /// The newest release at the last check, when it is newer than the daemon.
    public var latest: String?
    /// When the daemon last asked GitHub.
    public var checkedAt: Date?
    /// `latest` goes in as soon as the daemon runs nothing.
    public var queued: Bool
    /// The release being installed: the daemon restarts as it goes in, and connections drop.
    public var installing: String?
    /// A newer release that failed to install: `update.log` in the daemon's home says why.
    public var failed: String?
    /// Why this daemon can't replace itself, in the daemon's words: it is then updated the way it
    /// was installed.
    public var cannot: String?

    public init(current: String, mode: UpdateMode = .auto, latest: String? = nil, checkedAt: Date? = nil,
                queued: Bool = false, installing: String? = nil, failed: String? = nil, cannot: String? = nil) {
        self.current = current
        self.mode = mode
        self.latest = latest
        self.checkedAt = checkedAt
        self.queued = queued
        self.installing = installing
        self.failed = failed
        self.cannot = cannot
    }

    private enum CodingKeys: String, CodingKey {
        case current, mode, latest, queued, installing, failed, cannot
        case checkedAtMs = "checked_at_ms"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        current = try c.decode(String.self, forKey: .current)
        // A mode a newer daemon adds reads as the one that installs nothing by itself.
        mode = (try? c.decode(UpdateMode.self, forKey: .mode)) ?? .check
        latest = try c.decodeIfPresent(String.self, forKey: .latest)
        checkedAt = try c.decodeIfPresent(UInt64.self, forKey: .checkedAtMs).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        queued = try c.decodeIfPresent(Bool.self, forKey: .queued) ?? false
        installing = try c.decodeIfPresent(String.self, forKey: .installing)
        failed = try c.decodeIfPresent(String.self, forKey: .failed)
        cannot = try c.decodeIfPresent(String.self, forKey: .cannot)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(current, forKey: .current)
        try c.encode(mode, forKey: .mode)
        try c.encodeIfPresent(latest, forKey: .latest)
        try c.encodeIfPresent(checkedAt.map { UInt64($0.timeIntervalSince1970 * 1000) }, forKey: .checkedAtMs)
        if queued { try c.encode(true, forKey: .queued) }
        try c.encodeIfPresent(installing, forKey: .installing)
        try c.encodeIfPresent(failed, forKey: .failed)
        try c.encodeIfPresent(cannot, forKey: .cannot)
    }

    /// The daemon is on its way to a new version by itself: it will restart once it runs nothing,
    /// or is restarting now.
    public var isUnderWay: Bool { installing != nil || queued }
}
