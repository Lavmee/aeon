import Foundation

/// Mirror of `status.json`, written by `aeond` every two seconds.
struct DaemonStatus: Decodable, Equatable {
    let pid: Int32
    let version: String
    let endpointId: String
    let hostName: String
    let online: Bool
    let relayUrl: String?
    let claudeBin: String
    let pairingOpen: Bool
    let devices: [Device]
    let running: [Run]
    /// Sessions open in Claude Code on this Mac with the aeon mod (absent from older daemons).
    let desktop: [DesktopSession]?
    /// Enabled hosted agents the daemon has heard from (absent from older daemons).
    let agents: [HostedAgent]?
    /// Only present once the daemon has completed the shared App Server handshake.
    let codexSocket: String?
    /// How the daemon updates itself (absent from older daemons).
    let update: Update?
    /// Harnesses disabled on this daemon (absent when all are enabled or on older daemons).
    let disabledAgents: [String]?
    let updatedAtMs: UInt64

    struct Device: Decodable, Equatable, Identifiable {
        let id: String
        let name: String
        let pairedAtMs: UInt64
        let connected: Bool
        /// What its app said it is (`mac`); absent for a phone and from older daemons.
        let kind: String?
        /// The Aeon app on this Mac.
        let local: Bool?

        var isThisMac: Bool { local == true }
    }

    struct Run: Decodable, Equatable, Identifiable {
        var id: String { sessionId }
        let sessionId: String
        let cwd: String
        let device: String
        let startedAtMs: UInt64
    }

    struct DesktopSession: Decodable, Equatable, Identifiable {
        var id: String { sessionId }
        let sessionId: String
        let surface: String?
        let busy: Bool
    }

    struct HostedAgent: Decodable, Equatable, Identifiable {
        let id: String
        let connected: Bool
        let sessions: Int
        let busy: Int
    }

    struct Update: Decodable, Equatable {
        /// `auto`, `check` or `off`, as `aeond update --mode` set it.
        let mode: String
        /// A release newer than the daemon.
        let latest: String?
        /// The release being installed.
        let installing: String?
        /// A newer release that failed to install: `update.log` says why.
        let failed: String?
    }

    var updatedAt: Date { Date(timeIntervalSince1970: TimeInterval(updatedAtMs) / 1000) }

    static func load(from url: URL) -> DaemonStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(DaemonStatus.self, from: data)
    }
}
