import AppKit
import Foundation
import Observation

/// Desktop chooses its transport at launch. A second App Server sees the same history
/// but cannot steer the first one's turns. Open Desktop on the socket aeond actually
/// joined, leaving any running instance alone until its owner quits it.
@MainActor
@Observable
final class CodexDesktop {
    private static let bundleId = "com.openai.codex"
    private static let launchKey = "codex.sharedLaunch"
    private(set) var running = false
    private(set) var shared = false
    private(set) var starting = false
    private(set) var waiting = false
    private(set) var error: String?
    private var application: URL?
    private var launchTask: Task<Void, Never>?

    var available: Bool { application != nil }

    private static var instances: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).filter { !$0.isTerminated }
    }

    func refresh(_ controller: DaemonController) {
        guard controller.isAgentEnabled("codex") else {
            cancel()
            return
        }
        let apps = Self.instances
        application = apps.first?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleId)
        running = !apps.isEmpty
        // An ordinary launch from Finder can have its own private server, even if
        // the shared daemon is still running from yesterday.
        let last = UserDefaults.standard.string(forKey: Self.launchKey)
        shared = controller.status?.codexSocket.map { socket in
            apps.contains { Self.launchID($0, socket: socket) == last && last != nil }
        } ?? false
        if waiting && !running { open(controller) }
    }

    func open(_ controller: DaemonController) {
        guard let application, !starting, controller.isAgentEnabled("codex") else { return }
        error = nil
        if !Self.instances.isEmpty {
            waiting = true
            return
        }
        waiting = false
        starting = true
        launchTask = Task {
            defer { starting = false }
            do {
                if controller.status?.codexSocket == nil && ProcessInfo.processInfo.environment["AEON_CODEX_SOCKET"] == nil {
                    try await Self.startServer(in: application, path: controller.shellPath ?? ShellEnvironment.fallbackPath)
                }
                // A private server may still be completing a turn. The daemon only
                // switches between turns, and only advertises a verified socket.
                for _ in 0..<120 {
                    try Task.checkCancellation()
                    guard controller.isAgentEnabled("codex"), Self.instances.isEmpty else { return }
                    if let socket = controller.status?.codexSocket {
                        let configuration = try Self.configuration(socket: socket)
                        let app = try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
                        UserDefaults.standard.set(Self.launchID(app, socket: socket), forKey: Self.launchKey)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
                throw CocoaError(.fileReadUnknown)
            } catch is CancellationError {
                return
            } catch {
                self.error = String(localized: "Couldn’t connect to Codex App Server")
            }
        }
    }

    func cancel() {
        waiting = false
        launchTask?.cancel()
        launchTask = nil
        error = nil
    }

    private static func launchID(_ app: NSRunningApplication, socket: String) -> String? {
        guard let date = app.launchDate else { return nil }
        return "\(app.processIdentifier) \(date.timeIntervalSince1970) \(socket)"
    }

    /// The ws client uses the URL path up to the colon as the Unix socket path.
    /// localhost keeps this connection out of the app's remote proxy.
    static func configuration(socket: String) throws -> NSWorkspace.OpenConfiguration {
        guard socket.hasPrefix("/"), socket.utf8.count < 104,
              socket.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                  || "/_-.".utf8.contains($0) }) else { throw CocoaError(.fileReadInvalidFileName) }
        let configuration = NSWorkspace.OpenConfiguration()
        var env = ["CODEX_APP_SERVER_WS_URL": "ws+unix://localhost\(socket):/rpc"]
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"] { env["CODEX_HOME"] = home }
        configuration.environment = env
        return configuration
    }

    /// Codex manages the service so restarting Aeon cannot interrupt Desktop's turns.
    /// Only an explicit launch from the menu may start it. Never restart a running server.
    nonisolated static func startServer(in app: URL, path: String) async throws {
        let resources = app.appendingPathComponent("Contents/Resources")
        guard let cli = ["codex-cli/bin/codex", "codex"].map({ resources.appendingPathComponent($0) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        process.executableURL = cli
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path
        process.environment = environment
        process.arguments = ["app-server", "daemon", "start"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<200 {
            if !process.isRunning {
                guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CocoaError(.executableLoad)
    }
}
