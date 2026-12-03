import AeonCore
import Foundation

/// The models each agent on each Mac offers, as the agent there last listed them for its own picker
/// (Claude's desktop app's too): the composer's menu has them at once, from the last launch as
/// well, and the Mac is asked again now and then.
@MainActor @Observable
final class ModelCatalog {
    static let shared = ModelCatalog()

    private static let keptKey = "models.byAgent"
    /// By the Mac and the agent (`key`).
    private var lists: [String: [ModelOption]] {
        didSet {
            if let data = try? JSONEncoder().encode(lists) { UserDefaults.standard.set(data, forKey: Self.keptKey) }
        }
    }
    /// When each list was last asked for: the Mac keeps it hours itself.
    @ObservationIgnored private var asked: [String: Date] = [:]

    private init() {
        // Lists kept before they said which model is the default.
        UserDefaults.standard.removeObject(forKey: "models.byHost")
        let data = UserDefaults.standard.data(forKey: Self.keptKey)
        lists = data.flatMap { try? JSONDecoder().decode([String: [ModelOption]].self, from: $0) } ?? [:]
    }

    /// The models of the Mac's `agent` (none: its first); none until the Mac has told.
    func models(hostId: String?, agent: String? = nil) -> [ModelOption] {
        hostId.flatMap { lists[Self.key($0, agent)] } ?? []
    }

    /// Asks the Mac for the agent's models, unless they were asked for in the last ten minutes.
    func refresh(hostId: String, agent: String? = nil, host: RemoteHost) async {
        let key = Self.key(hostId, agent)
        if let last = asked[key], Date.now.timeIntervalSince(last) < 600 { return }
        asked[key] = .now
        do {
            let list = try await host.models(agent: agent)
            if !list.isEmpty, lists[key] != list { lists[key] = list }
        } catch {
            // Asked again next time.
            asked[key] = nil
        }
    }

    private static func key(_ hostId: String, _ agent: String?) -> String {
        "\(hostId)\n\(agent ?? "")"
    }
}

/// How the composer and the card name the Mac's models.
enum ModelChoice {
    /// The chip's word for the model: its name, short where the agent gives one (`V4-Pro`); for
    /// the default, the name of what it is now (`Opus 5.5`), or "Model" while the Mac hasn't said.
    static func shortTitle(_ value: String?, in models: [ModelOption]) -> String {
        let model = if let value { models.first { $0.value == value } } else { defaultModel(in: models) }
        guard let model else { return value ?? String(localized: "Model") }
        return model.shortName ?? model.displayName
    }

    /// Under the card's title: "Default · Opus 5.5", or the model's name.
    static func title(_ value: String?, in models: [ModelOption]) -> String {
        guard let value else { return defaultName(in: models).map { String(localized: "Default · \($0)") } ?? String(localized: "Default") }
        return name(value, in: models)
    }

    /// What the default is now (`Opus 5.5`), when the Mac said.
    static func defaultName(in models: [ModelOption]) -> String? {
        defaultModel(in: models)?.displayName
    }

    /// The model the default is now, when the Mac said.
    private static func defaultModel(in models: [ModelOption]) -> ModelOption? {
        guard let resolved = models.first(where: \.isDefault)?.resolvedModel else { return nil }
        return models.first { !$0.isDefault && $0.resolvedModel == resolved }
    }

    /// The ones the agent's picker shows first, and the rest, which it keeps under "More
    /// models". The default is in neither: the list has it as "Default".
    static func split(_ models: [ModelOption]) -> (main: [ModelOption], others: [ModelOption]) {
        let picked = models.filter { !$0.isDefault }
        return (picked.filter { !$0.more }, picked.filter(\.more))
    }

    private static func name(_ value: String, in models: [ModelOption]) -> String {
        models.first { $0.value == value }?.displayName ?? value
    }
}
