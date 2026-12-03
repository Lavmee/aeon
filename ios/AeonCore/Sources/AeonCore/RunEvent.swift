import Foundation

/// What a run on the Mac tells of the agent at work, in the same terms for every agent: its
/// events (`run_event` frames, mirroring `RunEvent` in `proto/src/run.rs`) and the run's other
/// frames. What the agent says and does comes with the session's timeline.
public enum RunEvent: Sendable, Equatable {
    /// The agent is up in the session; for a new session this is the first time its id is known.
    case started(sessionId: String)
    /// A turn began while none ran: on a message, or the agent's own as work it left in the
    /// background ended. Neither the run's first turn nor one a message that waited begins
    /// (`messageSent`) is told.
    case turnStarted
    /// The agent began a thought in its main thread.
    case thinkingStarted
    /// More words of the thought under way.
    case thinking(String)
    /// The thought under way is over: the timeline has it.
    case thinkingEnded
    /// The agent's tasks under way, all of them, on every change: those left in the background
    /// keep the run going between turns.
    case tasks([RunTask])
    /// The agent compacts the conversation since then; `nil` once it is done.
    case compacting(since: Date?)
    case turnEnded(TurnReport)
    /// An event this app doesn't know.
    case unknown
    /// The agent waits for a reply (`RemoteHost.reply`).
    case permission(PermissionRequest)
    /// A message sent with this id during the turn went to the agent as it ended: its turn follows
    /// the turn's end this comes before, and the run goes on for it.
    case messageSent(id: String)
    /// Another client answered this permission request (a notification, another window), or the
    /// agent no longer waits for it.
    case permissionResolved(requestId: String)
    /// The Mac reported a problem (the run may still finish normally).
    case failure(String)
    case finished(sessionId: String?, exitCode: Int32?)
}

extension RunEvent: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type, text, tasks, outcome, error, steps
        case sessionId = "session_id"
        case sinceMs = "since_ms"
        case durationMs = "duration_ms"
        case limitShare = "limit_share"
        case sessionCostUsd = "session_cost_usd"
        case nextLine = "next_line"
    }

    /// One of the run's events, as a `run_event` frame carries it.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "started": self = .started(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "turn_started": self = .turnStarted
        case "thinking_started": self = .thinkingStarted
        case "thinking": self = .thinking(try c.decode(String.self, forKey: .text))
        case "thinking_ended": self = .thinkingEnded
        case "tasks": self = .tasks(try c.decode([RunTask].self, forKey: .tasks))
        case "compacting":
            let since = try c.decodeIfPresent(UInt64.self, forKey: .sinceMs)
            self = .compacting(since: since.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) })
        case "turn_ended":
            self = .turnEnded(TurnReport(
                outcome: try c.decode(TurnReport.Outcome.self, forKey: .outcome),
                error: try c.decodeIfPresent(String.self, forKey: .error),
                duration: try c.decodeIfPresent(Int64.self, forKey: .durationMs).map { .milliseconds($0) },
                steps: try c.decodeIfPresent(Int.self, forKey: .steps),
                limitShare: try c.decodeIfPresent(Double.self, forKey: .limitShare),
                sessionCostUSD: try c.decodeIfPresent(Double.self, forKey: .sessionCostUsd),
                nextLine: try c.decodeIfPresent(UInt64.self, forKey: .nextLine)
            ))
        default: self = .unknown
        }
    }
}

/// A task of the agent's under way: a command or an agent it may leave in the background.
public struct RunTask: Decodable, Sendable, Hashable {
    public let id: String
    /// What it does, as the agent put it.
    public let title: String?

    public init(id: String, title: String?) {
        self.id = id
        self.title = title
    }
}

/// How a turn ended, as the run measured it.
public struct TurnReport: Sendable, Equatable {
    public enum Outcome: String, Decodable, Sendable {
        case done
        /// Someone stopped it.
        case stopped
        /// It took as many steps as the agent may take in one turn.
        case stepLimit = "step_limit"
        case failed
        /// An outcome this app doesn't know.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Outcome(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let outcome: Outcome
    /// What the agent said of its failure, when it said something.
    public let error: String?
    public let duration: Duration?
    /// The model's requests in the turn.
    public let steps: Int?
    /// How far the turn moved the subscription's five-hour limit, in percent, when it moved it.
    public let limitShare: Double?
    /// What the whole session has cost from its start at the API's prices, only for an account
    /// without limits: not the turn's price.
    public let sessionCostUSD: Double?
    /// The session's next line as the turn ended: the turn's end goes before it, and the timeline
    /// may bring the turn's last records after this.
    public let nextLine: UInt64?

    public init(outcome: Outcome, error: String? = nil, duration: Duration? = nil, steps: Int? = nil, limitShare: Double? = nil,
                sessionCostUSD: Double? = nil, nextLine: UInt64? = nil) {
        self.outcome = outcome
        self.error = error
        self.duration = duration
        self.steps = steps
        self.limitShare = limitShare
        self.sessionCostUSD = sessionCostUSD
        self.nextLine = nextLine
    }
}
