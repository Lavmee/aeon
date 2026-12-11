import AppKit
import Foundation
import Observation

/// Aeon's plugin in DeepSeek Harness, which serves DSH's sessions to the daemon: whether the DSH
/// app's profile has it, as new as the one this app carries, and adding it there.
///
/// DSH adds plugins to its app's `desktop` profile only through the CLI it carries, and only while
/// it is closed. The plugin goes in from a copy in the daemon's home, not from this bundle: the
/// profile keeps the path it was added from and reads it again on later installs, and the app's
/// path changes with its updates.
@MainActor
@Observable
final class HarnessPlugin {
    enum State: Equatable {
        /// No DSH on this Mac, or no plugin in this app (`swift run`): nothing to offer.
        case absent
        /// DSH hasn't been opened yet, so it has no profile to add the plugin to.
        case unopened
        case missing
        /// Older than the one this app carries.
        case outdated
        case current
    }

    static let bundleId = "com.deepseek.dsh"
    nonisolated static let package = "aeon-dsh"

    private(set) var state = State.absent
    private(set) var installing = false
    private(set) var error: String?

    /// The plugin this app carries, which `scripts/build-app.sh` puts there.
    private let carried = Bundle.main.resourceURL?.appendingPathComponent("dsh-plugin")
    /// Where DSH adds it from.
    private let copy: URL
    /// DSH's home: `~/.dsh`, or `DSH_HOME` as DSH itself takes it.
    private let dshHome: URL

    init(daemonHome: URL) {
        copy = daemonHome.appendingPathComponent("dsh-plugin")
        dshHome = ProcessInfo.processInfo.environment["DSH_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh")
    }

    private var profile: URL { dshHome.appendingPathComponent("profiles/desktop") }

    func refresh() {
        guard !installing else { return }
        let fresh = currentState()
        if fresh != state { state = fresh }
    }

    private func currentState() -> State {
        guard let carried, let version = Self.version(at: carried),
              NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleId) != nil else { return .absent }
        guard FileManager.default.fileExists(atPath: profile.appendingPathComponent("package.json").path) else {
            return .unopened
        }
        guard let installed = Self.version(at: profile.appendingPathComponent("node_modules/\(Self.package)")) else {
            return .missing
        }
        // A newer one of one's own, added from the repository, stays.
        return installed.compare(version, options: .numeric) == .orderedAscending ? .outdated : .current
    }

    private static func version(at package: URL) -> String? {
        guard let data = try? Data(contentsOf: package.appendingPathComponent("package.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return manifest["version"] as? String
    }

    /// Adds the carried plugin to DSH's profile, or puts it in place of an older one.
    func install() {
        error = nil
        guard let carried, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleId) else {
            return
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleId).isEmpty else {
            error = String(localized: "Quit DeepSeek Harness first: it takes plugins only while closed")
            return
        }
        installing = true
        let copy = self.copy
        let profile = self.profile
        let cli = app.appendingPathComponent("Contents/Resources/runtime/cli/bin/dsh")
        Task {
            let failure = await Task.detached { Self.add(carried, from: copy, into: profile, cli: cli) }.value
            installing = false
            if let failure { error = String(localized: "DeepSeek Harness didn’t take the plugin: \(failure)") }
            refresh()
        }
    }

    /// Copies the plugin to `copy` and has DSH's CLI add it from there: what went wrong, if anything.
    nonisolated private static func add(_ carried: URL, from copy: URL, into profile: URL, cli: URL) -> String? {
        let files = FileManager.default
        do {
            if files.fileExists(atPath: copy.path) { try files.removeItem(at: copy) }
            try files.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: carried, to: copy)
        } catch {
            return error.localizedDescription
        }
        // pnpm skips re-copying an injected `file:` directory when its path in the profile's
        // lockfile has not changed, so an existing install must be removed before re-adding.
        if isDeclared(in: profile),
           let failure = run(cli, arguments: ["plugin", "--profile", "desktop", "remove", package]) {
            return failure
        }
        return run(cli, arguments: ["plugin", "--profile", "desktop", "add", "file:\(copy.path)"])
    }

    nonisolated private static func isDeclared(in profile: URL) -> Bool {
        guard let data = try? Data(contentsOf: profile.appendingPathComponent("package.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        for section in ["dependencies", "devDependencies", "optionalDependencies"] {
            if let deps = manifest[section] as? [String: Any], deps[package] != nil {
                return true
            }
        }
        return false
    }

    nonisolated private static func run(_ cli: URL, arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return error.localizedDescription }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        // DSH says what was wrong first, then where the run's log is.
        return text.split(separator: "\n").first { $0.hasPrefix("dsh:") && !$0.hasPrefix("dsh: warning:") }
            .map(String.init)
            ?? String(localized: "exit code \(process.terminationStatus)")
    }
}
