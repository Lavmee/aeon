import Foundation

/// What Claude Code keeps on a machine that the phone may carry to another: projects' memory,
/// skills, mods and settings. Mirrors `ClaudeInventory` in `proto/src/lib.rs`; paths are relative
/// to Claude Code's folder (`~/.claude`).
public struct ClaudeInventory: Codable, Sendable, Equatable {
    public var projects: [ClaudeProject]
    public var skills: [ClaudeEntry]
    public var plugins: [ClaudePlugin]
    /// `settings.json`, but the mods' keys.
    public var settings: [String: JSONValue]

    public init(projects: [ClaudeProject] = [], skills: [ClaudeEntry] = [], plugins: [ClaudePlugin] = [], settings: [String: JSONValue] = [:]) {
        self.projects = projects
        self.skills = skills
        self.plugins = plugins
        self.settings = settings
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projects = try c.decodeIfPresent([ClaudeProject].self, forKey: .projects) ?? []
        skills = try c.decodeIfPresent([ClaudeEntry].self, forKey: .skills) ?? []
        plugins = try c.decodeIfPresent([ClaudePlugin].self, forKey: .plugins) ?? []
        settings = try c.decodeIfPresent([String: JSONValue].self, forKey: .settings) ?? [:]
    }
}

/// A project, by the folder Claude Code keeps it under: its memory is in `projects/<key>/memory/`.
public struct ClaudeProject: Codable, Sendable, Equatable {
    public var key: String
    public var path: String?
    /// `github.com/owner/repo`: how a project is told on two machines, whose paths differ.
    public var remote: String
    public var memory: [ClaudeEntry]

    public init(key: String, path: String? = nil, remote: String, memory: [ClaudeEntry] = []) {
        self.key = key
        self.path = path
        self.remote = remote
        self.memory = memory
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        remote = try c.decode(String.self, forKey: .remote)
        memory = try c.decodeIfPresent([ClaudeEntry].self, forKey: .memory) ?? []
    }
}

public struct ClaudeEntry: Codable, Sendable, Equatable {
    public var path: String
    public var mtimeMs: UInt64

    public init(path: String, mtimeMs: UInt64) {
        self.path = path
        self.mtimeMs = mtimeMs
    }

    enum CodingKeys: String, CodingKey {
        case path
        case mtimeMs = "mtime_ms"
    }
}

/// A file with its bytes (base64 on the wire).
public struct ClaudeFile: Codable, Sendable, Equatable {
    public var path: String
    public var data: Data
    public var mtimeMs: UInt64

    public init(path: String, data: Data, mtimeMs: UInt64) {
        self.path = path
        self.data = data
        self.mtimeMs = mtimeMs
    }

    enum CodingKeys: String, CodingKey {
        case path, data
        case mtimeMs = "mtime_ms"
    }
}

/// A mod, `name@marketplace`.
public struct ClaudePlugin: Codable, Sendable, Equatable {
    public var id: String
    public var enabled: Bool
    public var source: PluginSource?

    public init(id: String, enabled: Bool, source: PluginSource? = nil) {
        self.id = id
        self.enabled = enabled
        self.source = source
    }
}

/// A marketplace's source: `github` (`owner/repo`), `git` and `url`, `directory` (a folder there,
/// with its git remote: the same marketplace elsewhere is that machine's clone of it).
public struct PluginSource: Codable, Sendable, Equatable {
    public var kind: String
    public var value: String
    public var remote: String?

    public init(kind: String, value: String, remote: String? = nil) {
        self.kind = kind
        self.value = value
        self.remote = remote
    }
}

public struct PluginInstall: Codable, Sendable, Equatable {
    public var id: String
    public var source: String

    public init(id: String, source: String) {
        self.id = id
        self.source = source
    }
}

public struct PluginResult: Codable, Sendable, Equatable {
    public var id: String
    public var ok: Bool
    public var note: String

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ok = try c.decode(Bool.self, forKey: .ok)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}
