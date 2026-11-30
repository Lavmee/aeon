import AeonCore
import Foundation

/// What is synced between two machines and how, as picked on the sync screen, kept per pair:
/// the direction, each item turned on or off, and whether the app syncs them itself.
struct ClaudeSyncSetup: Codable, Equatable {
    var direction: ClaudeSyncPlan.Direction = .oneWay
    /// Items turned on or off; one not here is as `defaultPick` says.
    var picked: [String: Bool] = [:]
    /// Synced when the app comes to the front, at most every `ClaudeSyncAutomation.every`.
    var auto = false
    var lastRunAt: Date?
    var lastResult: String?

    /// Memory, skills and mods are carried unless turned off; a setting only when turned on, as it
    /// may hold a path of the other machine's.
    static func defaultPick(_ item: ClaudeSyncPlan.Item) -> Bool { item.kind != .setting }

    func isPicked(_ item: ClaudeSyncPlan.Item) -> Bool { picked[item.id] ?? Self.defaultPick(item) }

    func pickedIds(in plan: ClaudeSyncPlan) -> Set<String> {
        Set(plan.items.filter { $0.canSync && isPicked($0) }.map(\.id))
    }

    static func load(from a: String, to b: String) -> ClaudeSyncSetup {
        UserDefaults.standard.data(forKey: key(a, b)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? ClaudeSyncSetup()
    }

    func save(from a: String, to b: String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key(a, b))
        }
    }

    private static func key(_ a: String, _ b: String) -> String { "claudeSync.\(a).\(b)" }

    /// The pair shown last on the sync screen.
    static var lastPair: (from: String, to: String)? {
        get {
            guard let pair = UserDefaults.standard.stringArray(forKey: "claudeSync.lastPair"), pair.count == 2 else { return nil }
            return (pair[0], pair[1])
        }
        set { UserDefaults.standard.set(newValue.map { [$0.from, $0.to] }, forKey: "claudeSync.lastPair") }
    }

    /// Pairs whose items the app syncs by itself.
    static var autoPairs: [(from: String, to: String)] {
        get { (UserDefaults.standard.array(forKey: "claudeSync.autoPairs") as? [[String]] ?? []).filter { $0.count == 2 }.map { ($0[0], $0[1]) } }
        set { UserDefaults.standard.set(newValue.map { [$0.from, $0.to] }, forKey: "claudeSync.autoPairs") }
    }
}

/// One sync between two paired machines: their inventories, the plan, the picked items carried.
@MainActor
enum ClaudeSyncRun {
    static func plan(from a: PairedHost, to b: PairedHost, direction: ClaudeSyncPlan.Direction, app: AppModel) async throws
        -> (ClaudeSyncPlan, RemoteHost, RemoteHost) {
        guard let ra = app.remote(for: a.id), let rb = app.remote(for: b.id) else { throw RemoteError(String(localized: "No device key")) }
        async let ia = ra.claudeInventory()
        async let ib = rb.claudeInventory()
        let plan = ClaudeSyncPlan(a: try await ia, b: try await ib, nameA: a.word, nameB: b.word, direction: direction)
        return (plan, ra, rb)
    }

    /// What a sync did, in a line.
    static func describe(_ outcome: ClaudeSyncPlan.Outcome, from a: PairedHost, to b: PairedHost) -> String {
        var parts: [String] = []
        if outcome.filesToB > 0 { parts.append(String(localized: "files on \(b.word): \(outcome.filesToB)")) }
        if outcome.filesToA > 0 { parts.append(String(localized: "files on \(a.word): \(outcome.filesToA)")) }
        if outcome.settings > 0 { parts.append(String(localized: "settings: \(outcome.settings)")) }
        if outcome.mods > 0 { parts.append(String(localized: "mods: \(outcome.mods)")) }
        var line = parts.isEmpty ? String(localized: "Everything already matched") : String(localized: "Done: \(parts.joined(separator: ", "))")
        if !outcome.failures.isEmpty { line += ". " + String(localized: "Didn't install: \(outcome.failures.joined(separator: "; "))") }
        return line
    }
}

/// The syncs the app runs by itself, for pairs that asked: when it comes to the front.
@MainActor
enum ClaudeSyncAutomation {
    static let every: TimeInterval = 15 * 60
    private static var isRunning = false

    static func runIfDue(app: AppModel) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        for pair in ClaudeSyncSetup.autoPairs {
            guard let a = app.hosts.first(where: { $0.id == pair.from }), let b = app.hosts.first(where: { $0.id == pair.to }) else { continue }
            var setup = ClaudeSyncSetup.load(from: a.id, to: b.id)
            guard setup.auto, Date.now.timeIntervalSince(setup.lastRunAt ?? .distantPast) >= every else { continue }
            do {
                let (plan, ra, rb) = try await ClaudeSyncRun.plan(from: a, to: b, direction: setup.direction, app: app)
                let outcome = try await plan.run(setup.pickedIds(in: plan), a: ra, b: rb)
                setup.lastResult = ClaudeSyncRun.describe(outcome, from: a, to: b)
            } catch {
                setup.lastResult = String(localized: "Couldn't sync: \(error.localizedDescription)")
            }
            setup.lastRunAt = .now
            setup.save(from: a.id, to: b.id)
        }
    }
}
