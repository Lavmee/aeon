import Foundation
import Testing
@testable import CCRemoteCore

/// A machine's Claude Code files in memory, as a daemon would read and write them.
private actor FakeMachine: ClaudeMachine {
    var files: [String: ClaudeFile]
    var settings: [String: JSONValue] = [:]
    var installed: [PluginInstall] = []

    init(_ files: [String: (String, UInt64)]) {
        self.files = files.reduce(into: [:]) { $0[$1.key] = ClaudeFile(path: $1.key, data: Data($1.value.0.utf8), mtimeMs: $1.value.1) }
    }

    func claudeRead(_ paths: [String]) async throws -> [ClaudeFile] {
        try paths.map { path in
            guard let file = files[path] else { throw RemoteError("no \(path)") }
            return file
        }
    }

    func claudeWrite(files: [ClaudeFile], settings: [String: JSONValue], plugins: [PluginInstall]) async throws -> [PluginResult] {
        for file in files { self.files[file.path] = file }
        self.settings.merge(settings) { $1 }
        installed += plugins
        return []
    }

    func text(_ path: String) -> String? { files[path].map { String(decoding: $0.data, as: UTF8.self) } }

    var inventoryEntries: [ClaudeEntry] { files.values.map { ClaudeEntry(path: $0.path, mtimeMs: $0.mtimeMs) } }
}

struct ClaudeSyncPlanTests {
    private let mac = "projects/-Users-sam-code-app/memory/"
    private let server = "projects/-root-app/memory/"

    private func inventories(_ a: FakeMachine, _ b: FakeMachine) async -> (ClaudeInventory, ClaudeInventory) {
        let ea = await a.inventoryEntries, eb = await b.inventoryEntries
        let ia = ClaudeInventory(projects: [
            ClaudeProject(key: "-Users-sam-code-app", path: "/Users/sam/code/app", remote: "github.com/o/app",
                          memory: ea.filter { $0.path.hasPrefix(mac) }),
            // A worktree of the same repository, with less memory: not the one synced.
            ClaudeProject(key: "-Users-sam-wt-app-x", path: "/Users/sam/wt/app/x", remote: "github.com/o/app"),
            ClaudeProject(key: "-Users-sam-code-solo", path: "/Users/sam/code/solo", remote: "github.com/o/solo",
                          memory: [ClaudeEntry(path: "projects/-Users-sam-code-solo/memory/x.md", mtimeMs: 1)]),
        ], skills: ea.filter { $0.path.hasPrefix("skills/") })
        let ib = ClaudeInventory(projects: [
            ClaudeProject(key: "-root-app", path: "/root/app", remote: "github.com/o/app", memory: eb.filter { $0.path.hasPrefix(server) }),
        ], skills: eb.filter { $0.path.hasPrefix("skills/") })
        return (ia, ib)
    }

    @Test func memoryGoesBothWaysAndTheIndexKeepsEveryPointer() async throws {
        let a = FakeMachine([
            mac + "MEMORY.md": ("- [A](a.md) — from mac\n- [S](s.md) — both\n", 1_000_000),
            mac + "a.md": ("mac a", 1_000_000),
            mac + "s.md": ("old s", 1_000_000),
            "skills/mine/SKILL.md": ("skill", 1_000_000),
        ])
        let b = FakeMachine([
            server + "MEMORY.md": ("- [S](s.md) — both\n- [B](b.md) — from server\n", 2_000_000),
            server + "b.md": ("server b", 2_000_000),
            server + "s.md": ("new s", 2_000_000),
        ])
        let (ia, ib) = await inventories(a, b)
        let plan = ClaudeSyncPlan(a: ia, b: ib, nameA: "Mac", nameB: "Annex", direction: .twoWay)
        let app = try #require(plan.items.first { $0.id == "memory:github.com/o/app" })
        #expect(app.canSync && app.detail == "→ 1 · ← 2 · индекс сольётся")
        let solo = try #require(plan.items.first { $0.id == "memory:github.com/o/solo" })
        #expect(!solo.canSync && solo.detail == "Нет клона на Annex")

        let outcome = try await plan.run(Set(plan.items.map(\.id)), a: a, b: b)
        #expect(outcome.filesToB == 3 && outcome.filesToA == 3) // a.md, the skill, the index; b.md, s.md, the index
        #expect(await b.text(server + "a.md") == "mac a")
        #expect(await a.text(mac + "b.md") == "server b")
        #expect(await a.text(mac + "s.md") == "new s")
        // A copy keeps the time of the file it came from.
        #expect(await a.files[mac + "s.md"]?.mtimeMs == 2_000_000)
        let index = "- [S](s.md) — both\n- [B](b.md) — from server\n- [A](a.md) — from mac\n"
        #expect(await a.text(mac + "MEMORY.md") == index)
        #expect(await b.text(server + "MEMORY.md") == index)
        #expect(await b.text("skills/mine/SKILL.md") == "skill")

        // Afterwards, nothing differs.
        let (again_a, again_b) = await inventories(a, b)
        let again = ClaudeSyncPlan(a: again_a, b: again_b, nameA: "Mac", nameB: "Annex", direction: .twoWay)
        #expect(again.items.filter(\.canSync).map(\.id) == [])
    }

    @Test func oneWayLeavesWhatIsNewerOrOnlyThere() async throws {
        let a = FakeMachine([mac + "s.md": ("old s", 1_000_000), mac + "a.md": ("mac a", 1_000_000)])
        let b = FakeMachine([server + "s.md": ("new s", 2_000_000), server + "b.md": ("server b", 2_000_000)])
        let (ia, ib) = await inventories(a, b)
        let plan = ClaudeSyncPlan(a: ia, b: ib, nameA: "Mac", nameB: "Annex", direction: .oneWay)
        let app = try #require(plan.items.first { $0.id == "memory:github.com/o/app" })
        #expect(app.detail == "→ 1 · на Annex новее: 1")
        // Not picked: nothing moves.
        #expect(try await plan.run([], a: a, b: b) == ClaudeSyncPlan.Outcome())
        _ = try await plan.run([app.id], a: a, b: b)
        #expect(await b.text(server + "a.md") == "mac a")
        #expect(await b.text(server + "s.md") == "new s")
        #expect(await a.text(mac + "b.md") == nil)
    }

    @Test func modsComeFromTheSameMarketplaceAndSettingsByKey() async throws {
        let a = ClaudeInventory(
            projects: [ClaudeProject(key: "-Users-sam-cc", path: "/Users/sam/cc", remote: "github.com/o/cc")],
            plugins: [
                ClaudePlugin(id: "swift@skills", enabled: true, source: PluginSource(kind: "github", value: "o/skills")),
                ClaudePlugin(id: "cc@cc", enabled: true, source: PluginSource(kind: "directory", value: "/Users/sam/cc", remote: "github.com/o/cc")),
                ClaudePlugin(id: "local@mine", enabled: true, source: PluginSource(kind: "directory", value: "/Users/sam/mine")),
                ClaudePlugin(id: "off@skills", enabled: false, source: PluginSource(kind: "github", value: "o/skills")),
            ],
            settings: ["theme": .string("auto"), "attribution": .object(["commit": .string("")]), "enabledPlugins": .object([:])])
        let b = ClaudeInventory(
            projects: [ClaudeProject(key: "-root-cc", path: "/root/cc", remote: "github.com/o/cc")],
            settings: ["theme": .string("dark"), "model": .string("opus")])

        let oneWay = ClaudeSyncPlan(a: a, b: b, nameA: "Mac", nameB: "Annex", direction: .oneWay)
        let byId = Dictionary(uniqueKeysWithValues: oneWay.items.map { ($0.id, $0) })
        #expect(byId["mod:swift@skills"]?.canSync == true)
        #expect(byId["mod:cc@cc"]?.canSync == true)
        #expect(byId["mod:local@mine"]?.canSync == false)
        #expect(byId["mod:off@skills"] == nil && byId["setting:enabledPlugins"] == nil)
        #expect(byId["setting:theme"]?.detail == "dark → auto")
        #expect(byId["setting:model"] == nil)

        let server = FakeMachine([:])
        _ = try await oneWay.run(["mod:swift@skills", "mod:cc@cc", "setting:theme"], a: FakeMachine([:]), b: server)
        #expect(await server.installed == [PluginInstall(id: "cc@cc", source: "/root/cc"), PluginInstall(id: "swift@skills", source: "o/skills")])
        #expect(await server.settings == ["theme": .string("auto")])

        let twoWay = ClaudeSyncPlan(a: a, b: b, nameA: "Mac", nameB: "Annex", direction: .twoWay)
        let both = Dictionary(uniqueKeysWithValues: twoWay.items.map { ($0.id, $0) })
        #expect(both["setting:theme"]?.canSync == false)
        #expect(both["setting:model"]?.detail == "← opus")
        #expect(both["setting:attribution"]?.detail == "→ {…}")
    }

    @Test func encodesMessageIdsAndTheirTakingBackLikeTheRustSide() throws {
        func object(_ value: some Encodable) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        }
        let edit = try object(Request.editMessage(sessionId: "s", id: "m", text: "new"))
        #expect(edit["type"] as? String == "edit_message" && edit["session_id"] as? String == "s")
        #expect(edit["id"] as? String == "m" && edit["text"] as? String == "new")
        let message = try object(DesktopAction.message("hi", id: "m"))
        #expect(message["type"] as? String == "message" && message["id"] as? String == "m")
        #expect(try object(DesktopAction.message("hi"))["id"] == nil)
        #expect(try object(RunInput.message(text: "hi", id: "m"))["id"] as? String == "m")
    }

    @Test func encodesTheWriteRequestLikeTheRustSide() throws {
        let request = Request.claudeWrite(files: [ClaudeFile(path: "skills/a/SKILL.md", data: Data("hi".utf8), mtimeMs: 5)],
                                          settings: ["theme": .string("dark")], plugins: [])
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(object["type"] as? String == "claude_write")
        let file = try #require((object["files"] as? [[String: Any]])?.first)
        #expect(file["data"] as? String == "aGk=" && file["mtime_ms"] as? Int == 5)
        #expect(object["plugins"] == nil)
    }
}
