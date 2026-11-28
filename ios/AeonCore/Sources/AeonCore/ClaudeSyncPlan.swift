import Foundation

/// A machine whose Claude Code files the phone reads and writes: a paired Mac or server.
public protocol ClaudeMachine: Sendable {
    func claudeRead(_ paths: [String]) async throws -> [ClaudeFile]
    func claudeWrite(files: [ClaudeFile], settings: [String: JSONValue], plugins: [PluginInstall]) async throws -> [PluginResult]
}

extension RemoteHost: ClaudeMachine {}

/// Two machines' Claude Code side by side: each project's memory, skill, mod and setting as an
/// item, what differs, and what carrying it over takes. Things go from `a` to `b`; both ways, each
/// side gets what the other has newer.
///
/// Projects are matched by their git remote: Claude Code keeps memory by a project's path, and
/// paths differ between machines. The newer copy of a file wins and nothing is deleted; one way,
/// a file newer on `b` stays. `MEMORY.md`, a project's index of its memories, is merged line by
/// line instead, so that memories written on both sides keep their pointers.
public struct ClaudeSyncPlan: Sendable {
    public enum Direction: String, Codable, Sendable, CaseIterable {
        case oneWay, twoWay
    }

    public enum Side: Sendable, Hashable {
        case a, b

        var other: Side { self == .a ? .b : .a }
    }

    public struct Item: Identifiable, Sendable {
        public enum Kind: String, Sendable, CaseIterable {
            case memory, skill, mod, setting
        }

        /// `memory:github.com/owner/repo`, `skill:name`, `mod:name@market`, `setting:key`: the
        /// same on every look, for what was picked to be remembered.
        public let id: String
        public let kind: Kind
        public let title: String
        /// What it comes to: `→ 2 ← 1`, `Same`, or why it can't go.
        public let detail: String
        /// There is something to carry, and a way to carry it.
        public let canSync: Bool
        fileprivate let work: Work
    }

    /// What one sync did.
    public struct Outcome: Sendable, Equatable {
        public var filesToA = 0
        public var filesToB = 0
        public var settings = 0
        public var mods = 0
        /// Mods that didn't install, with why.
        public var failures: [String] = []
    }

    public let items: [Item]
    public let direction: Direction

    /// Files whose times are this close are the same write.
    static let slackMs: UInt64 = 2000
    static let index = "MEMORY.md"
    /// Keys of a mod's settings: they come and go with the mods.
    static let pluginKeys: Set<String> = ["enabledPlugins", "extraKnownMarketplaces"]

    public init(a: ClaudeInventory, b: ClaudeInventory, nameA: String, nameB: String, direction: Direction) {
        self.direction = direction
        let names: [Side: String] = [.a: nameA, .b: nameB]
        let both = direction == .twoWay
        var items: [Item] = []

        // Memory, a project at a time.
        let projectsA = Self.projects(a.projects), projectsB = Self.projects(b.projects)
        let remotes = Set(projectsA.filter { !$0.value.memory.isEmpty }.keys)
            .union(both ? Set(projectsB.filter { !$0.value.memory.isEmpty }.keys) : [])
        for remote in remotes.sorted(by: { Self.repoName($0).localizedStandardCompare(Self.repoName($1)) == .orderedAscending }) {
            let id = "memory:" + remote, title = Self.repoName(remote)
            guard let pa = projectsA[remote], let pb = projectsB[remote] else {
                let missing = projectsA[remote] == nil ? Side.a : .b
                items.append(Item(id: id, kind: .memory, title: title, detail: String(localized: "No clone on \(names[missing]!)", bundle: .module), canSync: false, work: Work()))
                continue
            }
            let (work, detail) = Self.files(pa.memory, pb.memory, prefixA: "projects/\(pa.key)/memory/",
                                            prefixB: "projects/\(pb.key)/memory/", both: both, mergeIndex: true, nameB: nameB)
            items.append(Item(id: id, kind: .memory, title: title, detail: detail, canSync: !work.isEmpty, work: work))
        }

        // Skills, each a folder.
        let skillsA = Self.skills(a.skills), skillsB = Self.skills(b.skills)
        let skillNames = Set(skillsA.keys).union(both ? Set(skillsB.keys) : [])
        for name in skillNames.sorted() {
            let prefix = "skills/\(name)/"
            let (work, detail) = Self.files(skillsA[name] ?? [], skillsB[name] ?? [], prefixA: prefix, prefixB: prefix,
                                            both: both, mergeIndex: false, nameB: nameB)
            items.append(Item(id: "skill:" + name, kind: .skill, title: name, detail: detail, canSync: !work.isEmpty, work: work))
        }

        // Mods: enabled on one side, installed on the other from the same marketplace.
        let enabledA = Dictionary(a.plugins.filter(\.enabled).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let enabledB = Dictionary(b.plugins.filter(\.enabled).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let modIds = Set(enabledA.keys).union(both ? Set(enabledB.keys) : [])
        for modId in modIds.sorted() {
            let id = "mod:" + modId, title = modId.split(separator: "@").first.map(String.init) ?? modId
            if enabledA[modId] != nil, enabledB[modId] != nil {
                items.append(Item(id: id, kind: .mod, title: title, detail: String(localized: "On both", bundle: .module), canSync: false, work: Work()))
                continue
            }
            let (from, plugin) = enabledA[modId].map { (Side.a, $0) } ?? (Side.b, enabledB[modId]!)
            let target = from.other
            let targetProjects = target == .a ? projectsA : projectsB
            switch Self.installSource(plugin.source, on: targetProjects) {
            case .success(let source):
                var work = Work()
                work.installs[target] = [PluginInstall(id: modId, source: source)]
                items.append(Item(id: id, kind: .mod, title: title, detail: String(localized: "\(from == .a ? "→" : "←") install on \(names[target]!)", bundle: .module),
                                  canSync: true, work: work))
            case .failure(let why):
                items.append(Item(id: id, kind: .mod, title: title, detail: why.message(names[from]!), canSync: false, work: Work()))
            }
        }

        // Settings, a key at a time.
        let keys = Set(a.settings.keys).union(both ? Set(b.settings.keys) : []).subtracting(Self.pluginKeys)
        for key in keys.sorted() {
            let id = "setting:" + key
            let va = a.settings[key], vb = b.settings[key]
            if va == vb {
                items.append(Item(id: id, kind: .setting, title: key, detail: String(localized: "Same: \(Self.preview(va))", bundle: .module), canSync: false, work: Work()))
                continue
            }
            var work = Work()
            let detail: String
            if let va, !both || vb == nil {
                work.settings[.b] = [key: va]
                detail = vb.map { "\(Self.preview($0)) → \(Self.preview(va))" } ?? "→ \(Self.preview(va))"
            } else if let vb, va == nil {
                work.settings[.a] = [key: vb]
                detail = "← \(Self.preview(vb))"
            } else {
                items.append(Item(id: id, kind: .setting, title: key, detail: String(localized: "Different — pick one direction", bundle: .module), canSync: false, work: Work()))
                continue
            }
            items.append(Item(id: id, kind: .setting, title: key, detail: detail, canSync: true, work: work))
        }
        self.items = items
    }

    /// Carries the picked items over: reads what each side gives, then writes each side's share.
    public func run(_ picked: Set<String>, a: any ClaudeMachine, b: any ClaudeMachine) async throws -> Outcome {
        let works = items.filter { picked.contains($0.id) && $0.canSync }.map(\.work)
        var reads: [Side: Set<String>] = [:]
        for work in works {
            for copy in work.copies { reads[copy.from, default: []].insert(copy.fromPath) }
            for merge in work.merges {
                reads[.a, default: []].insert(merge.aPath)
                reads[.b, default: []].insert(merge.bPath)
            }
        }
        let fromA = reads[.a] ?? [], fromB = reads[.b] ?? []
        async let readA = Self.read(a, fromA)
        async let readB = Self.read(b, fromB)
        let got: [Side: [String: ClaudeFile]] = [.a: try await readA, .b: try await readB]

        var files: [Side: [ClaudeFile]] = [:]
        var settings: [Side: [String: JSONValue]] = [:]
        var installs: [Side: [PluginInstall]] = [:]
        let now = UInt64(Date.now.timeIntervalSince1970 * 1000)
        for work in works {
            for copy in work.copies {
                guard let file = got[copy.from]?[copy.fromPath] else { continue }
                files[copy.from.other, default: []].append(ClaudeFile(path: copy.toPath, data: file.data, mtimeMs: file.mtimeMs))
            }
            for merge in work.merges {
                guard let fa = got[.a]?[merge.aPath], let fb = got[.b]?[merge.bPath] else { continue }
                let ta = String(decoding: fa.data, as: UTF8.self), tb = String(decoding: fb.data, as: UTF8.self)
                let merged = Data((merge.aIsNewer ? Self.mergeIndex(newer: ta, older: tb) : Self.mergeIndex(newer: tb, older: ta)).utf8)
                if merged != fb.data { files[.b, default: []].append(ClaudeFile(path: merge.bPath, data: merged, mtimeMs: now)) }
                if merge.toA, merged != fa.data { files[.a, default: []].append(ClaudeFile(path: merge.aPath, data: merged, mtimeMs: now)) }
            }
            for (side, values) in work.settings { settings[side, default: [:]].merge(values) { $1 } }
            for (side, mods) in work.installs { installs[side, default: []].append(contentsOf: mods) }
        }

        let filesA = files[.a] ?? [], filesB = files[.b] ?? []
        let settingsA = settings[.a] ?? [:], settingsB = settings[.b] ?? [:]
        let installsA = installs[.a] ?? [], installsB = installs[.b] ?? []
        async let wroteA = Self.write(a, filesA, settingsA, installsA)
        async let wroteB = Self.write(b, filesB, settingsB, installsB)
        let results = try await wroteA + wroteB
        var outcome = Outcome()
        outcome.filesToA = files[.a]?.count ?? 0
        outcome.filesToB = files[.b]?.count ?? 0
        outcome.settings = (settings[.a]?.count ?? 0) + (settings[.b]?.count ?? 0)
        outcome.mods = results.filter(\.ok).count
        outcome.failures = results.filter { !$0.ok }.map { "\($0.id): \($0.note)" }
        return outcome
    }

    /// The newer index, then the lines only the older one has: a pointer written on either side
    /// stays.
    static func mergeIndex(newer: String, older: String) -> String {
        var lines = newer.trimmingCharacters(in: .newlines).isEmpty ? [] : newer.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        var have = Set(lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        for line in older.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, have.insert(trimmed).inserted {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Building

    fileprivate struct Copy: Sendable {
        let from: Side
        let fromPath: String
        let toPath: String
    }

    fileprivate struct Merge: Sendable {
        let aPath: String
        let bPath: String
        let aIsNewer: Bool
        /// Both ways the merged index goes to `a` too.
        let toA: Bool
    }

    fileprivate struct Work: Sendable {
        var copies: [Copy] = []
        var merges: [Merge] = []
        var settings: [Side: [String: JSONValue]] = [:]
        var installs: [Side: [PluginInstall]] = [:]

        var isEmpty: Bool { copies.isEmpty && merges.isEmpty && settings.isEmpty && installs.isEmpty }
    }

    /// A machine's project for each remote: the folder with the most memory, the shorter path of
    /// two (a worktree's is longer than its repository's).
    private static func projects(_ list: [ClaudeProject]) -> [String: ClaudeProject] {
        var best: [String: ClaudeProject] = [:]
        for project in list {
            guard let current = best[project.remote] else {
                best[project.remote] = project
                continue
            }
            let better = project.memory.count != current.memory.count
                ? project.memory.count > current.memory.count
                : (project.path?.count ?? .max) < (current.path?.count ?? .max)
            if better { best[project.remote] = project }
        }
        return best
    }

    private static func skills(_ entries: [ClaudeEntry]) -> [String: [ClaudeEntry]] {
        Dictionary(grouping: entries) { $0.path.split(separator: "/").dropFirst().first.map(String.init) ?? "" }
            .filter { !$0.key.isEmpty }
    }

    /// The files of one folder on both sides, by their names under `prefixA` and `prefixB`.
    private static func files(_ listA: [ClaudeEntry], _ listB: [ClaudeEntry], prefixA: String, prefixB: String,
                              both: Bool, mergeIndex: Bool, nameB: String) -> (Work, String) {
        func byName(_ list: [ClaudeEntry], _ prefix: String) -> [String: UInt64] {
            Dictionary(list.filter { $0.path.hasPrefix(prefix) }.map { (String($0.path.dropFirst(prefix.count)), $0.mtimeMs) },
                       uniquingKeysWith: { max($0, $1) })
        }
        let ma = byName(listA, prefixA), mb = byName(listB, prefixB)
        var work = Work()
        var toB = 0, toA = 0, merged = 0, newerOnB = 0
        for name in Set(ma.keys).union(mb.keys).sorted() {
            let pa = prefixA + name, pb = prefixB + name
            switch (ma[name], mb[name]) {
            case (.some, nil):
                work.copies.append(Copy(from: .a, fromPath: pa, toPath: pb)); toB += 1
            case (nil, .some):
                if both { work.copies.append(Copy(from: .b, fromPath: pb, toPath: pa)); toA += 1 }
            case let (x?, y?):
                let differ = x > y + slackMs || y > x + slackMs
                if mergeIndex, name == index {
                    if differ { work.merges.append(Merge(aPath: pa, bPath: pb, aIsNewer: x >= y, toA: both)); merged += 1 }
                } else if x > y + slackMs {
                    work.copies.append(Copy(from: .a, fromPath: pa, toPath: pb)); toB += 1
                } else if y > x + slackMs {
                    if both { work.copies.append(Copy(from: .b, fromPath: pb, toPath: pa)); toA += 1 } else { newerOnB += 1 }
                }
            case (nil, nil):
                break
            }
        }
        var parts: [String] = []
        if toB > 0 { parts.append("→ \(toB)") }
        if toA > 0 { parts.append("← \(toA)") }
        if merged > 0 { parts.append(String(localized: "the index will merge", bundle: .module)) }
        if newerOnB > 0 { parts.append(String(localized: "newer on \(nameB): \(newerOnB)", bundle: .module)) }
        return (work, parts.isEmpty ? String(localized: "Same", bundle: .module) : parts.joined(separator: " · "))
    }

    private enum NoSource: Error {
        case unknown, onlyThere

        func message(_ origin: String) -> String {
            switch self {
            case .unknown: String(localized: "Where it comes from is unknown", bundle: .module)
            case .onlyThere: String(localized: "Its marketplace is a folder only on \(origin)", bundle: .module)
            }
        }
    }

    /// What `claude plugin marketplace add` takes on the target: a GitHub repository or a URL as
    /// they are, a folder as the target's clone of the same repository.
    private static func installSource(_ source: PluginSource?, on target: [String: ClaudeProject]) -> Result<String, NoSource> {
        guard let source else { return .failure(.unknown) }
        switch source.kind {
        case "github", "git", "url":
            return .success(source.value)
        case "directory":
            guard let remote = source.remote, let path = target[remote]?.path else { return .failure(.onlyThere) }
            return .success(path)
        default:
            return .failure(.unknown)
        }
    }

    private static func repoName(_ remote: String) -> String {
        remote.split(separator: "/").last.map(String.init) ?? remote
    }

    /// A setting's value in a few characters.
    static func preview(_ value: JSONValue?) -> String {
        switch value {
        case nil: String(localized: "none", bundle: .module)
        case .string(let s)?: s.isEmpty ? String(localized: "“”", bundle: .module) : (s.count > 24 ? String(s.prefix(24)) + "…" : s)
        case .number(let n)?: n.rounded() == n ? String(Int(n)) : String(n)
        case .bool(let b)?: b ? String(localized: "yes", bundle: .module) : String(localized: "no", bundle: .module)
        case .array(let list)?: "[\(list.count)]"
        case .object(let fields)?: fields.isEmpty ? "{}" : "{…}"
        case .null?: "null"
        }
    }

    private static func read(_ machine: any ClaudeMachine, _ paths: Set<String>) async throws -> [String: ClaudeFile] {
        guard !paths.isEmpty else { return [:] }
        let files = try await machine.claudeRead(paths.sorted())
        return Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func write(_ machine: any ClaudeMachine, _ files: [ClaudeFile], _ settings: [String: JSONValue],
                              _ installs: [PluginInstall]) async throws -> [PluginResult] {
        guard !files.isEmpty || !settings.isEmpty || !installs.isEmpty else { return [] }
        return try await machine.claudeWrite(files: files, settings: settings, plugins: installs)
    }
}
