import AppKit
import Foundation
import Observation

/// Aeon's plugin in Antigravity, which serves Antigravity Desktop App sessions to the daemon:
/// whether `~/.gemini/config/plugins/aeon` has it enabled as new as the one this app carries, and
/// installing or updating it there.
@MainActor
@Observable
final class AntigravityPlugin {
    enum State: Equatable {
        /// No Antigravity on this Mac, or no plugin in this app (`swift run`): nothing to offer.
        case absent
        case missing
        /// Older than the one this app carries.
        case outdated
        case current
    }

    nonisolated static let bundleId = "com.google.antigravity"
    nonisolated static let pluginName = "aeon"
    nonisolated static let sidecarId = "aeon/aeon-agy"

    private(set) var state = State.absent
    private(set) var installing = false
    private(set) var error: String?

    /// The plugin this app carries, which `scripts/build-app.sh` puts there.
    private let carried = Bundle.main.resourceURL?.appendingPathComponent("agy-plugin")
    private let configRoot: URL

    init() {
        configRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config")
    }

    private var installedDir: URL { configRoot.appendingPathComponent("plugins/\(Self.pluginName)") }
    private var configFile: URL { configRoot.appendingPathComponent("config.json") }

    func refresh() {
        guard !installing else { return }
        let fresh = currentState()
        if fresh != state { state = fresh }
    }

    private func currentState() -> State {
        guard let carried, let version = Self.version(at: carried),
              NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleId) != nil else { return .absent }
        guard let installed = Self.version(at: installedDir) else { return .missing }
        if installed.compare(version, options: .numeric) == .orderedAscending { return .outdated }
        return Self.isEnabled(in: configFile) ? .current : .missing
    }

    private static func version(at plugin: URL) -> String? {
        guard let data = try? Data(contentsOf: plugin.appendingPathComponent("plugin.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return manifest["version"] as? String
    }

    private static func isEnabled(in configFile: URL) -> Bool {
        guard let data = try? Data(contentsOf: configFile),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let plugins = config["plugins"] as? [String: Any],
           let pluginEntry = plugins[pluginName] as? [String: Any],
           pluginEntry["enabled"] as? Bool == false {
            return false
        }
        guard let sidecars = config["sidecars"] as? [String: Any],
              let sidecar = sidecars[sidecarId] as? [String: Any] else { return false }
        return sidecar["enabled"] as? Bool == true
    }

    /// Copies the carried plugin into `~/.gemini/config/plugins/aeon` and enables its sidecar.
    func install() {
        error = nil
        guard let carried, NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleId) != nil else {
            return
        }
        installing = true
        let dest = installedDir
        let configFile = self.configFile
        Task {
            let failure = await Task.detached { Self.write(carried, to: dest, configFile: configFile) }.value
            installing = false
            if let failure { error = String(localized: "Antigravity didn’t take the plugin: \(failure)") }
            refresh()
        }
    }

    nonisolated private static func write(_ carried: URL, to dest: URL, configFile: URL) -> String? {
        let files = FileManager.default
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".\(pluginName).staging")
        do {
            try files.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            try files.copyItem(at: carried, to: staging)
            let hookScript = staging.appendingPathComponent("scripts/pre-invocation.sh")
            if files.fileExists(atPath: hookScript.path) {
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScript.path)
            }
            if files.fileExists(atPath: dest.path) { try files.removeItem(at: dest) }
            try files.moveItem(at: staging, to: dest)
            try enableSidecar(in: configFile)
            return nil
        } catch {
            try? files.removeItem(at: staging)
            return error.localizedDescription
        }
    }

    nonisolated private static func enableSidecar(in configFile: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config: [String: Any] = [:]
        if let existing = try? Data(contentsOf: configFile),
           let parsed = try JSONSerialization.jsonObject(with: existing) as? [String: Any] {
            config = parsed
        }
        var sidecars = (config["sidecars"] as? [String: Any]) ?? [:]
        var entry = (sidecars[sidecarId] as? [String: Any]) ?? [:]
        entry["enabled"] = true
        sidecars[sidecarId] = entry
        config["sidecars"] = sidecars

        if var plugins = config["plugins"] as? [String: Any],
           var pluginEntry = plugins[pluginName] as? [String: Any],
           pluginEntry["enabled"] as? Bool == false {
            pluginEntry["enabled"] = true
            plugins[pluginName] = pluginEntry
            config["plugins"] = plugins
        }

        let encoded = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        var withNewline = encoded
        withNewline.append(0x0A)
        try withNewline.write(to: configFile, options: .atomic)
    }
}
