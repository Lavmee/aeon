import AeonCore
import Foundation

/// The agents each Mac serves sessions of, with their permission modes, as the Mac last listed
/// them: the composer's menus have them at once, from the last launch as well, and the Mac is asked
/// again now and then.
@MainActor @Observable
final class AgentCatalog {
    static let shared = AgentCatalog()

    private static let keptKey = "agents.byHost"
    private var lists: [String: [AgentInfo]] {
        didSet {
            if let data = try? JSONEncoder().encode(lists) { UserDefaults.standard.set(data, forKey: Self.keptKey) }
        }
    }
    /// When each Mac was last asked: its agents change only with the daemon.
    @ObservationIgnored private var asked: [String: Date] = [:]

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.keptKey)
        lists = data.flatMap { try? JSONDecoder().decode([String: [AgentInfo]].self, from: $0) } ?? [:]
    }

    /// The Mac's agent of this id, or its first for none; none until the Mac has told.
    func agent(_ id: String?, hostId: String?) -> AgentInfo? {
        guard let agents = hostId.flatMap({ lists[$0] }) else { return nil }
        guard let id else { return agents.first }
        return agents.first { $0.id == id }
    }

    /// The Mac's agents, its first first; none until the Mac has told.
    func agents(hostId: String?) -> [AgentInfo] {
        hostId.flatMap { lists[$0] } ?? []
    }

    /// Whether `id` (or the Mac's default agent when nil) is served by an external host rather
    /// than Claude Code directly.
    func isHosted(_ id: String?, hostId: String?) -> Bool {
        let resolved = id ?? agent(nil, hostId: hostId)?.id
        return resolved != nil && resolved != "claude"
    }

    /// The name of a session's agent when it isn't Claude Code, whose sessions name none and carry
    /// no mark of it.
    func tag(_ id: String?, hostId: String?) -> String? {
        guard let id, id != "claude" else { return nil }
        return name(id, hostId: hostId)
    }

    /// What the texts call the Mac's agent of this id: its own name once the Mac has listed its
    /// agents; until then the id, or for none the name of the first.
    func name(_ id: String?, hostId: String?) -> String {
        agent(id, hostId: hostId)?.name ?? id ?? AgentInfo.firstName
    }

    /// What tags and tabs call the Mac's agent of this id: its product (Claude Code), where the
    /// texts name the agent (Claude).
    func product(_ id: String?, hostId: String?) -> String {
        if let agent = agent(id, hostId: hostId) { return agent.productName }
        return id == nil ? AgentInfo.firstProduct : name(id, hostId: hostId)
    }

    /// Asks the Mac for its agents, unless it was asked in the last ten minutes (or `force` is set).
    func refresh(hostId: String, host: RemoteHost, force: Bool = false) async {
        if !force, let last = asked[hostId], Date.now.timeIntervalSince(last) < 600 { return }
        asked[hostId] = .now
        do {
            let agents = try await host.agents()
            if lists[hostId] != agents { lists[hostId] = agents }
        } catch let error as RemoteError where error.isOutdated {
            // A Mac from before agents: asked again once it is updated and the app relaunched.
        } catch {
            // Asked again next time.
            asked[hostId] = nil
        }
    }
}
