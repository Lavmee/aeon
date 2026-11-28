import AeonCore
import Foundation

/// The models each Mac offers, as Claude Code there last listed them for its own picker (the
/// desktop app's too): the composer's menu has them at once, from the last launch as well, and the
/// Mac is asked again now and then.
@MainActor @Observable
final class ModelCatalog {
    static let shared = ModelCatalog()

    private static let keptKey = "models.byHost"
    private var lists: [String: [ModelOption]] {
        didSet {
            if let data = try? JSONEncoder().encode(lists) { UserDefaults.standard.set(data, forKey: Self.keptKey) }
        }
    }
    /// When each Mac was last asked: the Mac keeps the list hours itself.
    @ObservationIgnored private var asked: [String: Date] = [:]

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.keptKey)
        lists = data.flatMap { try? JSONDecoder().decode([String: [ModelOption]].self, from: $0) } ?? [:]
    }

    /// The models of the Mac; until it tells (or if it is too old to), the aliases Claude Code
    /// has always taken.
    func models(hostId: String?) -> [ModelOption] {
        hostId.flatMap { lists[$0] }.flatMap { $0.isEmpty ? nil : $0 } ?? Self.aliases
    }

    /// Asks the Mac for its models, unless it was asked in the last ten minutes.
    func refresh(hostId: String, host: RemoteHost) async {
        if let last = asked[hostId], Date.now.timeIntervalSince(last) < 600 { return }
        asked[hostId] = .now
        do {
            let list = try await host.models()
            if !list.isEmpty, lists[hostId] != list { lists[hostId] = list }
        } catch {
            // Asked again next time.
            asked[hostId] = nil
        }
    }

    private static let aliases = [
        ModelOption(value: "default", displayName: "Default"),
        ModelOption(value: "opus", displayName: "Opus"),
        ModelOption(value: "sonnet", displayName: "Sonnet"),
        ModelOption(value: "haiku", displayName: "Haiku"),
    ]
}

/// How the composer and the card name the Mac's models.
enum ModelChoice {
    /// The chip's word for the model: its name; for the default, the name of what it is now
    /// (`Opus 5.5`), or "Model" while the Mac hasn't said.
    static func shortTitle(_ value: String?, in models: [ModelOption]) -> String {
        guard let value else { return defaultName(in: models) ?? String(localized: "Model") }
        return name(value, in: models)
    }

    /// Under the card's title: "Default · Opus 5.5", or the model's name.
    static func title(_ value: String?, in models: [ModelOption]) -> String {
        guard let value else { return defaultName(in: models).map { String(localized: "Default · \($0)") } ?? String(localized: "Default") }
        return name(value, in: models)
    }

    /// What the default is now (`Opus 5.5`), when the Mac said.
    static func defaultName(in models: [ModelOption]) -> String? {
        guard let resolved = models.first(where: \.isDefault)?.resolvedModel else { return nil }
        return models.first { !$0.isDefault && $0.resolvedModel == resolved }?.displayName
    }

    /// The ones Claude Code's picker shows first, by their aliases (`opus`), and the rest, by
    /// their full ids (`claude-opus-4-6`), which it keeps under "More models". The default is in
    /// neither: the list has it as "Default".
    static func split(_ models: [ModelOption]) -> (main: [ModelOption], others: [ModelOption]) {
        let picked = models.filter { !$0.isDefault }
        return (picked.filter { !$0.value.hasPrefix("claude-") }, picked.filter { $0.value.hasPrefix("claude-") })
    }

    private static func name(_ value: String, in models: [ModelOption]) -> String {
        models.first { $0.value == value }?.displayName ?? value
    }
}
