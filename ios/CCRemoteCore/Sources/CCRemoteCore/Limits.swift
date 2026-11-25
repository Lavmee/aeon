import Foundation

/// The subscription's limits as Claude on the Mac last saw them. They come with Claude's own
/// requests, so they age while nothing runs: `observedAt` says how old.
public struct AccountLimits: Codable, Sendable, Hashable {
    public let windows: [LimitWindow]
    public let observedAtMs: UInt64

    public init(windows: [LimitWindow], observedAtMs: UInt64) {
        self.windows = windows
        self.observedAtMs = observedAtMs
    }

    public var observedAt: Date {
        Date(timeIntervalSince1970: TimeInterval(observedAtMs) / 1000)
    }

    /// The five-hour window.
    public var session: LimitWindow? { windows.first { $0.kind == "five_hour" } }
    /// The weekly window.
    public var week: LimitWindow? { windows.first { $0.kind == "seven_day" } }
}

/// One window of the limits: how much of it is used, and when it starts over.
public struct LimitWindow: Codable, Sendable, Hashable {
    /// `five_hour`, `seven_day`, or another the account has.
    public let kind: String
    /// 0 to 100.
    public let usedPercent: Double
    public let resetsAtMs: UInt64?

    private enum CodingKeys: String, CodingKey {
        case kind
        case usedPercent = "used_percent"
        case resetsAtMs = "resets_at_ms"
    }

    public init(kind: String, usedPercent: Double, resetsAtMs: UInt64?) {
        self.kind = kind
        self.usedPercent = usedPercent
        self.resetsAtMs = resetsAtMs
    }

    public var resetsAt: Date? {
        resetsAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    /// Whether it has started over since it was read: its figure no longer holds.
    public func hasReset(now: Date = .now) -> Bool {
        resetsAt.map { $0 <= now } ?? false
    }
}
