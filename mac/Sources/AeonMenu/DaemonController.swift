import AppKit
import Foundation
import Observation
import ServiceManagement

/// Runs `aeond serve` as a child process, restarts it if it dies, and
/// reads its `status.json`. Pairing and revoking go through the daemon's own
/// subcommands, so the daemon stays the single owner of its files.
@MainActor
@Observable
final class DaemonController {
    enum Phase: Equatable {
        case starting
        case running
        /// Another `aeond` (e.g. from a terminal) holds the lock; we only watch it.
        case external
        case stopped
        case failed(String)
    }

    struct Pairing: Equatable {
        let uri: String
        let expiresAt: Date
        let devicesBefore: Set<String>
        var pairedDevice: String?
    }

    private(set) var phase: Phase = .starting
    private(set) var status: DaemonStatus?
    var pairing: Pairing?
    private(set) var actionError: String?
    /// The last "Check for Updates" found no newer release.
    private(set) var upToDate = false
    /// The mode just asked for, shown until `status.json` has it.
    private var updateModeAsked: String?
    /// Agent toggles just asked for, shown until `status.json` reflects them.
    private var agentToggleAsked: [String: Bool] = [:]
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    var claudeOverride: String? {
        didSet { UserDefaults.standard.set(claudeOverride, forKey: "claudeBin") }
    }

    let home: URL
    let logURL: URL
    /// Aeon's plugin in DeepSeek Harness, which the menu offers to add.
    let harness: HarnessPlugin
    /// Aeon's plugin in Antigravity, which the menu offers to add.
    let antigravity = AntigravityPlugin()
    let codex = CodexDesktop()
    private let daemonURL: URL?
    private var process: Process?
    /// The daemon exits when this pipe closes, including when this app crashes.
    private var lifeline: Pipe?
    private var stopping = false
    private var restartRequested = false
    private var restartDelay: Double = 1
    private var startedAt = Date()
    private var recentOutput: [String] = []
    private(set) var shellPath: String?
    private var logHandle: FileHandle?

    init() {
        let env = ProcessInfo.processInfo.environment
        home = env["AEON_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("aeond")
        logURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/aeond.log")
        harness = HarnessPlugin(daemonHome: home)
        daemonURL = Bundle.main.url(forAuxiliaryExecutable: "aeond")
            ?? env["AEON_BIN"].map { URL(fileURLWithPath: $0) }
        claudeOverride = UserDefaults.standard.string(forKey: "claudeBin")

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.process?.terminate() }
        }
        Task { await self.boot() }
    }

    // MARK: - Lifecycle

    private func boot() async {
        shellPath = await Task.detached { ShellEnvironment.loginShellPath() }.value
        start()
        var ticks = 0
        while true {
            refreshStatus()
            codex.refresh(self)
            // DSH and Antigravity configs change by hand, seldom: a look every few seconds is enough.
            if ticks % 5 == 0 {
                harness.refresh()
                antigravity.refresh()
            }
            ticks += 1
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func start() {
        guard process == nil else { return }
        guard let daemonURL else {
            phase = .failed(String(localized: "aeond isn’t next to the app"))
            return
        }
        stopping = false
        phase = .starting
        recentOutput = []

        let process = Process()
        process.executableURL = daemonURL
        var args = ["serve", "--exit-with-stdin"]
        if let claudeOverride { args += ["--claude-bin", claudeOverride] }
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = shellPath ?? ShellEnvironment.fallbackPath
        env["AEON_HOME"] = home.path
        process.environment = env

        let lifeline = Pipe()
        process.standardInput = lifeline
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        openLog()
        let log = logHandle
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            try? log?.write(contentsOf: data)
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
            Task { @MainActor in self?.remember(lines) }
        }
        process.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in self?.exited(code: code) }
        }
        do {
            try process.run()
            self.process = process
            self.lifeline = lifeline
            startedAt = Date()
        } catch {
            phase = .failed(String(localized: "Couldn’t start aeond: \(error.localizedDescription)"))
        }
    }

    func stop() {
        stopping = true
        terminate()
    }

    func restart() {
        if process == nil {
            start()
        } else {
            restartRequested = true
            terminate()
        }
    }

    /// SIGTERM, then SIGKILL if the daemon is still there three seconds later.
    private func terminate() {
        guard let process else { return }
        process.terminate()
        let pid = process.processIdentifier
        Task {
            try? await Task.sleep(for: .seconds(3))
            if self.process === process, process.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    private func exited(code: Int32) {
        process = nil
        lifeline = nil
        if restartRequested {
            restartRequested = false
            start()
            return
        }
        if stopping {
            phase = .stopped
            return
        }
        if code == 75 {
            phase = .external
            scheduleStart(after: 15)
            return
        }
        // Crash loop protection: back off unless it ran for a while.
        if Date().timeIntervalSince(startedAt) > 60 { restartDelay = 1 }
        let reason = lastMeaningfulLine() ?? String(localized: "exit code \(code)")
        phase = .failed(reason)
        scheduleStart(after: restartDelay)
        restartDelay = min(restartDelay * 2, 60)
    }

    private func scheduleStart(after seconds: Double) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !self.stopping { self.start() }
        }
    }

    private func refreshStatus() {
        let fresh = DaemonStatus.load(from: home.appendingPathComponent("status.json"))
            .flatMap { Date().timeIntervalSince($0.updatedAt) < 8 ? $0 : nil }
        if fresh != status { status = fresh }
        if let asked = updateModeAsked, fresh?.update?.mode == asked { updateModeAsked = nil }
        if let fresh {
            let disabled = Set(fresh.disabledAgents ?? [])
            agentToggleAsked = agentToggleAsked.filter { id, asked in !disabled.contains(id) != asked }
        }
        if fresh != nil, process != nil, phase == .starting || phase.isFailure { phase = .running }
        if fresh == nil, process != nil, phase == .running {
            // Alive but silent: hung. Say so and start it again.
            phase = .failed(String(localized: "the daemon isn’t answering; restarting"))
            restart()
        }
        if var pairing, pairing.pairedDevice == nil, let fresh {
            if let new = fresh.devices.first(where: { !pairing.devicesBefore.contains($0.id) }) {
                pairing.pairedDevice = new.name
                self.pairing = pairing
            }
        }
    }

    // MARK: - Actions

    func beginPairing() async {
        actionError = nil
        do {
            var args = ["pair", "--uri-only"]
            if let name = status?.hostName { args += ["--name", name] }
            let out = try await runTool(args)
            guard let uri = out.split(separator: "\n").last.map(String.init), uri.hasPrefix("aeon://") else {
                throw ToolError(message: String(localized: "unexpected answer: \(out)"))
            }
            pairing = Pairing(
                uri: uri,
                expiresAt: Date().addingTimeInterval(10 * 60),
                devicesBefore: Set(status?.devices.map(\.id) ?? []),
                pairedDevice: nil
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// A pairing link for the Aeon app on this Mac, which pairs as this Mac's own; a code the
    /// pairing window shows is replaced by a new one, as there is one at a time.
    func localPairingLink() async -> String? {
        actionError = nil
        do {
            var args = ["pair", "--uri-only", "--local"]
            if let name = status?.hostName { args += ["--name", name] }
            let out = try await runTool(args)
            guard let uri = out.split(separator: "\n").last.map(String.init), uri.hasPrefix("aeon://") else {
                throw ToolError(message: String(localized: "unexpected answer: \(out)"))
            }
            if let pairing, pairing.pairedDevice == nil {
                Task { await beginPairing() }
            }
            return uri
        } catch {
            actionError = error.localizedDescription
            return nil
        }
    }

    /// Shows what went wrong in the menu.
    func report(_ error: any Error) {
        actionError = error.localizedDescription
    }

    func clearActionError() {
        actionError = nil
    }

    var isDaemonManaged: Bool {
        phase != .external
    }

    func hostedAgent(_ id: String) -> DaemonStatus.HostedAgent? {
        status?.agents?.first { $0.id == id }
    }

    func revoke(_ device: DaemonStatus.Device) async {
        actionError = nil
        do {
            _ = try await runTool(["revoke", device.id])
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Whether the daemon installs a newer release by itself.
    var updatesAutomatically: Bool {
        (updateModeAsked ?? status?.update?.mode) == "auto"
    }

    func checkForUpdates() async {
        actionError = nil
        do {
            // aeond says "… is up to date" when nothing is newer; a newer release shows in its
            // status.
            upToDate = try await runTool(["update", "--check"]).contains("is up to date")
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Installs the newer release once the daemon runs nothing for a phone: the release's script
    /// quits this app and opens the new one.
    func installUpdate() async {
        actionError = nil
        do {
            _ = try await runTool(["update"])
        } catch {
            actionError = error.localizedDescription
        }
    }

    func setUpdatesAutomatically(_ on: Bool) async {
        actionError = nil
        let mode = on ? "auto" : "check"
        updateModeAsked = mode
        do {
            _ = try await runTool(["update", "--mode", mode])
        } catch {
            updateModeAsked = nil
            actionError = error.localizedDescription
        }
    }

    func isAgentEnabled(_ id: String) -> Bool {
        agentToggleAsked[id] ?? !(status?.disabledAgents?.contains(id) ?? (id == "codex" && status == nil))
    }

    func setAgent(_ id: String, enabled: Bool) async {
        actionError = nil
        agentToggleAsked[id] = enabled
        do {
            _ = try await runTool(["agents", enabled ? "enable" : "disable", id])
        } catch {
            agentToggleAsked.removeValue(forKey: id)
            actionError = error.localizedDescription
        }
    }

    func revealUpdateLog() {
        NSWorkspace.shared.open(home.appendingPathComponent("update.log"))
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            actionError = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func chooseClaude() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose the claude executable")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin")
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            claudeOverride = url.path
            restart()
        }
    }

    func resetClaude() {
        claudeOverride = nil
        restart()
    }

    func openLog() {
        if logHandle == nil {
            try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            logHandle = try? FileHandle(forWritingTo: logURL)
            _ = try? logHandle?.seekToEnd()
        }
    }

    func revealLog() {
        NSWorkspace.shared.open(logURL)
    }

    // MARK: - Helpers

    private func remember(_ lines: [String]) {
        recentOutput.append(contentsOf: lines)
        if recentOutput.count > 50 { recentOutput.removeFirst(recentOutput.count - 50) }
    }

    private func lastMeaningfulLine() -> String? {
        recentOutput.reversed()
            .map { $0.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }
            .first { $0.localizedCaseInsensitiveContains("error") || $0.contains("can't") }
    }

    struct ToolError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Runs a short `aeond` subcommand against the same home.
    private func runTool(_ args: [String]) async throws -> String {
        guard let daemonURL else { throw ToolError(message: String(localized: "aeond not found")) }
        let home = self.home
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = daemonURL
            process.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["AEON_HOME"] = home.path
            process.environment = env
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.terminationHandler = { proc in
                let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if proc.terminationStatus == 0 {
                    continuation.resume(returning: stdout)
                } else {
                    continuation.resume(throwing: ToolError(message: stderr.isEmpty ? stdout : stderr))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}

extension DaemonController.Phase {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
