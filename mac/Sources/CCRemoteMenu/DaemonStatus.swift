import Foundation

/// Mirror of `status.json`, written by `cc-remoted` every two seconds.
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
    /// Sessions open in Claude Code on this Mac with the cc-remote mod (absent from older daemons).
    let desktop: [DesktopSession]?
    let updatedAtMs: UInt64

    struct Device: Decodable, Equatable, Identifiable {
        let id: String
        let name: String
        let pairedAtMs: UInt64
        let connected: Bool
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

    var updatedAt: Date { Date(timeIntervalSince1970: TimeInterval(updatedAtMs) / 1000) }

    static func load(from url: URL) -> DaemonStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(DaemonStatus.self, from: data)
    }
}
