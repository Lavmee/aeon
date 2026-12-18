import AeonCore
import Foundation
import Observation
import SwiftUI

/// App-wide state: this phone's identity, the Macs it is paired with, and the sessions of the one
/// shown. The session list comes from what the phone kept at once, then from the Mac, which
/// sends each change as it happens while the app is in front.
@Observable
@MainActor
final class AppModel {
    /// Every Mac this phone is paired with.
    private(set) var hosts: [PairedHost] = []
    /// The Mac whose sessions are shown.
    private(set) var currentHostId: String?
    private(set) var sessions: [SessionInfo] = [] {
        didSet { groups = ProjectGroup.group(sessions) }
    }
    /// The sessions by folder, worked out when the list changes, not each time it is drawn.
    private(set) var groups: [ProjectGroup] = []
    /// Older sessions are on the Mac: the end of the list asks for them.
    private(set) var hasMoreSessions = false
    private(set) var isLoadingMore = false
    private(set) var connection: ConnectionState = .idle
    /// When the list last came from the Mac, to say how old it is while offline.
    private(set) var lastRefreshAt: Date?
    /// The subscription's limits as Claude on the Mac shown last saw them; kept for offline.
    private(set) var limits: AccountLimits?
    /// What Claude waits on in the shown Mac's sessions, the oldest first, as the Mac tells it to
    /// the Mac app: its "Needs You", its menu bar and its notifications. Empty on the iPhone, which
    /// doesn't ask, and with a Mac too old to tell (`knowsDecisions`).
    private(set) var decisions: [WaitingDecision] = []
    /// The shown Mac tells what waits in its sessions.
    private(set) var knowsDecisions = false
    /// Whether this app follows the decisions of every session: the Mac app does, beside the
    /// sessions it shows; the iPhone hears of them by push.
    #if os(macOS)
    static let followsDecisions = true
    #else
    static let followsDecisions = false
    #endif
    /// A pairing link opened from outside the app, waiting to be used.
    var pendingLink: PairingLink?
    /// A session asked to be shown from outside the window: a notification, the menu bar, an
    /// `aeon://session?host=…&id=…` link. The window that shows it takes it.
    var opening: SessionRoute?
    /// Shown when a pairing link for another Mac arrives.
    var isConfirmingNewHost = false
    var pairingError: String?
    /// A pin or an unpin the Mac couldn't do, for the list to say why.
    var pinFailure: PinFailure?

    @ObservationIgnored private let node: RemoteNode?
    @ObservationIgnored private let startupError: String?
    @ObservationIgnored private let store = LocalStore.shared
    /// Kept across navigation so a running turn and its permission prompts survive leaving the
    /// screen; the least recently opened idle ones are let go.
    @ObservationIgnored private var sessionModels: [String: SessionModel] = [:]
    @ObservationIgnored private var modelUse: [String] = []
    private static let keptModels = 8
    private static let currentHostKey = "currentHost"
    /// What a session in the list carries. Sessions kept from before lack something the list now
    /// shows (a last turn that ended in an error), and older ones are not asked for again unless
    /// they change: the Mac is asked for them once (`refreshKept`).
    private static let sessionsFormat = 1
    @ObservationIgnored private var isRefreshingKept = false

    init() {
        let savedKey = Keychain.string(for: .secretKey)
        do {
            let node = try RemoteNode(secretKeyHex: savedKey)
            if savedKey == nil {
                Keychain.set(node.secretKeyHex, for: .secretKey)
            }
            self.node = node
            startupError = nil
        } catch {
            node = nil
            startupError = error.localizedDescription
        }
        hosts = Self.loadHosts()
        let saved = UserDefaults.standard.string(forKey: Self.currentHostKey)
        currentHostId = hosts.contains { $0.id == saved } ? saved : hosts.first?.id
        limits = currentHostId.flatMap(Self.keptLimits(host:))
        Task { await store.prune() }
        #if os(iOS)
        PushNotifications.shared.attach(self)
        #endif
    }

    /// The Mac whose sessions are shown.
    var host: PairedHost? { hosts.first { $0.id == currentHostId } }

    var remote: RemoteHost? { currentHostId.flatMap(remote(for:)) }

    func remote(for hostId: String) -> RemoteHost? {
        node?.host(hostId)
    }

    var phoneId: String { node?.endpointId ?? "" }

    /// The distinct folders the agent's recent sessions were in, newest first: each agent has its
    /// own, as DeepSeek Harness's are its workspaces.
    func recentFolders(of agent: String?) -> [String] {
        var seen = Set<String>()
        return sessions.filter { isOf(agent, $0) }.compactMap(\.cwd).filter { seen.insert($0).inserted }
    }

    /// The branch each of the agent's recent folders was on in its newest session that names one.
    func recentBranches(of agent: String?) -> [String: String] {
        var branches: [String: String] = [:]
        for session in sessions where isOf(agent, session) {
            guard let cwd = session.cwd, branches[cwd] == nil,
                  let branch = session.gitBranch, !branch.isEmpty, branch != "HEAD" else { continue }
            branches[cwd] = branch
        }
        return branches
    }

    // MARK: Macs

    private static func loadHosts() -> [PairedHost] {
        if let data = Keychain.data(for: .hosts), let hosts = try? JSONDecoder().decode([PairedHost].self, from: data) {
            return hosts
        }
        // Earlier versions kept one Mac.
        guard let data = Keychain.data(for: .host), let host = try? JSONDecoder().decode(PairedHost.self, from: data) else { return [] }
        if let list = try? JSONEncoder().encode([host]) {
            Keychain.set(list, for: .hosts)
            Keychain.delete(.host)
        }
        return [host]
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            Keychain.set(data, for: .hosts)
        }
    }

    /// Shows another Mac's sessions: at once what the phone kept, then the Mac's.
    func select(hostId: String) {
        guard hostId != currentHostId, hosts.contains(where: { $0.id == hostId }) else { return }
        currentHostId = hostId
        UserDefaults.standard.set(hostId, forKey: Self.currentHostKey)
        sessions = []
        hasMoreSessions = false
        connection = .idle
        lastRefreshAt = nil
        limits = Self.keptLimits(host: hostId)
        decisions = []
        knowsDecisions = false
    }

    // MARK: Agents

    private static let pickedAgentsKey = "agents.picked"

    /// The agent each Mac's list shows, as its computer chip picked it, kept for the next launch.
    private var pickedAgents = UserDefaults.standard.dictionary(forKey: pickedAgentsKey) as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(pickedAgents, forKey: Self.pickedAgentsKey) }
    }

    /// The agent whose sessions the list shows on the shown Mac; none while the Mac serves one
    /// agent, or hasn't said which. An agent the Mac no longer serves gives way to its first.
    var shownAgent: String? {
        let agents = AgentCatalog.shared.agents(hostId: currentHostId)
        guard agents.count > 1, let hostId = currentHostId else { return nil }
        let picked = pickedAgents[hostId]
        return agents.first { $0.id == picked }?.id ?? agents.first?.id
    }

    /// Shows the agent's sessions of the shown Mac.
    func show(agent: String) {
        guard let hostId = currentHostId, agent != shownAgent else { return }
        pickedAgents[hostId] = agent
    }

    /// The agent of a session of the shown Mac: the one it names, or the Mac's first.
    func agent(of session: SessionInfo) -> String? {
        session.agent ?? AgentCatalog.shared.agents(hostId: currentHostId).first?.id
    }

    /// The agents whose lists the computer's chip switches between, in its order; one of none
    /// while the Mac serves one agent, or hasn't said which.
    var listedAgents: [String?] {
        let agents = AgentCatalog.shared.agents(hostId: currentHostId)
        return agents.count > 1 ? agents.map(\.id) : [nil]
    }

    /// The session is the shown agent's, or the Mac serves one agent.
    func isShown(_ session: SessionInfo) -> Bool {
        isOf(shownAgent, session)
    }

    /// The session is the agent's; any session is when the agent is none, a Mac of one agent.
    func isOf(_ agent: String?, _ session: SessionInfo) -> Bool {
        guard let agent else { return true }
        return self.agent(of: session) == agent
    }

    /// The agent's sessions by folder; every session's when the agent is none.
    func groups(of agent: String?) -> [ProjectGroup] {
        guard agent != nil else { return groups }
        return groups.compactMap { group in
            let sessions = group.sessions.filter { isOf(agent, $0) }
            return sessions.isEmpty ? nil : ProjectGroup(id: group.id, name: group.name, sessions: sessions)
        }
    }

    /// The shown agent's sessions by folder.
    var shownGroups: [ProjectGroup] { groups(of: shownAgent) }

    /// How many of the agent's sessions need the person, for its chip: those the list has, and
    /// those the Mac says wait.
    func waitingSessions(of agent: String) -> Int {
        let first = AgentCatalog.shared.agents(hostId: currentHostId).first?.id
        var ids = Set(decisions.filter { ($0.agent ?? first) == agent }.map(\.sessionId))
        for session in sessions where (session.agent ?? first) == agent && attention(for: session) == .waiting {
            ids.insert(session.id)
        }
        return ids.count
    }

    // MARK: Limits

    private static func limitsKey(_ host: String) -> String { "limits.\(host)" }

    /// The last reading of the Mac's limits, kept on the phone: none for an account without them,
    /// one that pays by the token.
    static func keptLimits(host: String) -> AccountLimits? {
        UserDefaults.standard.data(forKey: limitsKey(host)).flatMap { try? JSONDecoder().decode(AccountLimits.self, from: $0) }
    }

    private func take(_ reading: AccountLimits, hostId: String) {
        guard currentHostId == hostId, reading != limits else { return }
        limits = reading
        if let data = try? JSONEncoder().encode(reading) {
            UserDefaults.standard.set(data, forKey: Self.limitsKey(hostId))
        }
    }

    // MARK: Pairing

    /// Pairs with a Mac, adding it to the others, and shows it.
    func pair(_ link: PairingLink, deviceName: String) async throws {
        guard let node else { throw RemoteError(startupError ?? String(localized: "No device key")) }
        let isThisMac = (link.nonce != nil && link.nonce == thisMacNonce)
            || hosts.contains { $0.id == link.hostId && $0.isThisMac == true }
        #if os(macOS)
        let kind: String? = "mac"
        #else
        let kind: String? = nil
        #endif
        let name = try await node.pair(link, deviceName: deviceName, kind: kind)
        let host = PairedHost(id: link.hostId, name: name, os: link.os, isThisMac: isThisMac ? true : nil)
        if isThisMac { thisMacNonce = nil }
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        saveHosts()
        if currentHostId == host.id {
            connection = .idle
        } else {
            select(hostId: host.id)
        }
        #if os(iOS)
        // A Mac paired now hears where this phone takes pushes, if it takes them.
        PushNotifications.shared.tell(hostId: host.id)
        #endif
    }

    /// What the Mac app last asked the menu bar app on its Mac for: the link that comes back with
    /// it is this Mac's (`PairingLink.nonce`), and pairs without asking.
    @ObservationIgnored var thisMacNonce: String?

    func receive(_ url: URL) {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.scheme == "aeon",
           components.host == "session" {
            let value = { (name: String) in components.queryItems?.first { $0.name == name }?.value }
            if let hostId = value("host"), let sessionId = value("id"), hosts.contains(where: { $0.id == hostId }) {
                select(hostId: hostId)
                opening = SessionRoute(hostId: hostId, sessionId: sessionId, title: "")
            }
            return
        }
        guard let link = PairingLink(url.absoluteString) else { return }
        pendingLink = link
        let asked = link.nonce != nil && link.nonce == thisMacNonce
        if asked || hosts.isEmpty || hosts.contains(where: { $0.id == link.hostId }) {
            // The first Mac, or one already paired again (it may have forgotten this phone).
            Task { await pairPendingLink() }
        } else {
            isConfirmingNewHost = true
        }
    }

    /// Pairs with the link from `receive(_:)` after the person confirmed adding the Mac.
    func pairPendingLink() async {
        guard let link = pendingLink else { return }
        pendingLink = nil
        do {
            try await pair(link, deviceName: DeviceName.current)
        } catch {
            pairingError = error.localizedDescription
        }
    }

    /// What the Mac says waits: all of it at a stream's start, then what changed.
    private func take(waiting: [WaitingDecision], settled: [DecisionKey], all: Bool) {
        knowsDecisions = true
        var now = all ? [] : decisions
        let gone = Set(settled)
        now.removeAll { gone.contains($0.id) }
        let known = Set(now.map(\.id))
        now += waiting.filter { !known.contains($0.id) }
        now.sort { $0.askedAt < $1.askedAt }
        if now != decisions { decisions = now }
    }

    /// Forgets a Mac, what the phone kept of it, and its sessions' models; a push relay stops
    /// taking its pushes for this phone.
    func forget(hostId: String) {
        hosts.removeAll { $0.id == hostId }
        saveHosts()
        #if os(iOS)
        PushNotifications.shared.forgot(hostId: hostId)
        #endif
        for key in sessionModels.keys where key.hasPrefix(hostId + "|") {
            sessionModels[key] = nil
        }
        modelUse.removeAll { $0.hasPrefix(hostId + "|") }
        UserDefaults.standard.removeObject(forKey: Self.limitsKey(hostId))
        pickedAgents[hostId] = nil
        Task { await store.forget(host: hostId) }
        if currentHostId == hostId {
            currentHostId = nil
            sessions = []
            connection = .idle
            if let next = hosts.first {
                select(hostId: next.id)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.currentHostKey)
            }
        }
    }

    // MARK: Sessions

    /// Keeps the list current while the app is in front: the kept list at once, then the Mac's,
    /// then each change it sends. Returns when the calling task is cancelled or the Mac shown
    /// changes.
    func watchSessions() async {
        guard let hostId = currentHostId, let remote = remote(for: hostId) else { return }
        await showKept(hostId: hostId)
        var failures = 0
        var watching = true
        while !Task.isCancelled, currentHostId == hostId {
            if connection != .connected, sessions.isEmpty {
                connection = .connecting
            }
            do {
                if watching {
                    // Each stream's first decisions are all of them.
                    var firstDecisions = true
                    for try await event in remote.watchSessions(limit: 50, decisions: Self.followsDecisions) {
                        guard currentHostId == hostId else { return }
                        switch event {
                        case .page(let page):
                            takeNewest(page, hostId: hostId)
                            failures = 0
                            Task { await AgentCatalog.shared.refresh(hostId: hostId, host: remote, force: true) }
                            Task { await sendQueued(hostId: hostId) }
                            Task { await refreshKept(after: page, hostId: hostId) }
                        case .changed(let changed, let removed):
                            apply(changed: changed, removed: removed, hostId: hostId)
                        case .limits(let reading):
                            take(reading, hostId: hostId)
                        case .decisions(let waiting, let settled):
                            take(waiting: waiting, settled: settled, all: firstDecisions)
                            firstDecisions = false
                        }
                    }
                } else {
                    // A Mac with an older daemon: ask now and then instead.
                    takeNewest(try await remote.listSessions(limit: 50), hostId: hostId)
                    failures = 0
                    try await Task.sleep(for: .seconds(15))
                    continue
                }
            } catch {
                guard !Task.isCancelled, currentHostId == hostId else { return }
                if error.localizedDescription.contains("unknown variant") {
                    watching = false
                    continue
                }
                connection = .failed(explain(error))
            }
            failures += 1
            try? await Task.sleep(for: .seconds(min(30, pow(2, Double(failures - 1)))))
        }
    }

    /// What the phone kept of the list, while there is nothing else to show.
    private func showKept(hostId: String) async {
        guard sessions.isEmpty else { return }
        let kept = await store.sessions(host: hostId)
        if currentHostId == hostId, sessions.isEmpty, !kept.isEmpty {
            sessions = kept
            hasMoreSessions = true
        }
    }

    /// The newest page from the Mac, in place of the newest part of the list.
    private func takeNewest(_ page: SessionPage, hostId: String) {
        let oldest = page.sessions.last?.updatedAtMs ?? 0
        let ids = Set(page.sessions.map(\.id))
        // Older ones loaded before stay; newer ones not on the page are gone.
        let older = sessions.filter { !ids.contains($0.id) && $0.updatedAtMs < oldest }
        sessions = page.sessions + older
        for info in page.sessions {
            sessionModels[Self.key(hostId, info.id)]?.listed(info)
        }
        hasMoreSessions = page.more || !older.isEmpty
        connection = .connected
        lastRefreshAt = .now
        Task { await store.replaceNewest(page.sessions, host: hostId) }
    }

    /// The sessions kept from an older version of the app, past the newest page, as the Mac has
    /// them now: asked for page by page down to the oldest kept, once for each Mac. Search goes
    /// through the kept list, so it is brought up to date rather than dropped.
    private func refreshKept(after newest: SessionPage, hostId: String) async {
        let key = "sessionsFormat.\(hostId)"
        guard !isRefreshingKept, UserDefaults.standard.integer(forKey: key) < Self.sessionsFormat,
              let remote = remote(for: hostId) else { return }
        isRefreshingKept = true
        defer { isRefreshingKept = false }
        var cursor = newest.sessions.last?.updatedAtMs
        var more = newest.more
        while more, let before = cursor, let oldestKept = sessions.last?.updatedAtMs, before > oldestKept {
            guard let page = try? await remote.listSessions(limit: 50, beforeMs: before), currentHostId == hostId else { return }
            let fresh = Dictionary(page.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            sessions = sessions.map { fresh[$0.id] ?? $0 }
            await store.save(page.sessions, host: hostId)
            cursor = page.sessions.last?.updatedAtMs
            more = page.more
        }
        UserDefaults.standard.set(Self.sessionsFormat, forKey: key)
    }

    private func apply(changed: [SessionInfo], removed: [String], hostId: String) {
        var list = sessions
        let ids = Set(changed.map(\.id)).union(removed)
        list.removeAll { ids.contains($0.id) }
        list.append(contentsOf: changed)
        list.sort { $0.updatedAtMs > $1.updatedAtMs }
        sessions = list
        for info in changed {
            sessionModels[Self.key(hostId, info.id)]?.listed(info)
        }
        lastRefreshAt = .now
        let knownAgents = Set(AgentCatalog.shared.agents(hostId: hostId).map(\.id))
        let hasUnlistedAgent = changed.contains { info in
            let agentId = info.agent ?? "claude"
            return !knownAgents.contains(agentId)
        }
        if (!removed.isEmpty || hasUnlistedAgent), let remote = remote(for: hostId) {
            Task { await AgentCatalog.shared.refresh(hostId: hostId, host: remote, force: true) }
        }
        Task {
            await store.save(changed, host: hostId)
            await store.remove(removed, host: hostId)
        }
    }

    /// The next page of older sessions, when the end of the list comes into view.
    func loadMoreSessions() async {
        guard hasMoreSessions, !isLoadingMore, let hostId = currentHostId, let remote = remote(for: hostId),
              let oldest = sessions.last?.updatedAtMs
        else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await remote.listSessions(limit: 50, beforeMs: oldest)
            guard currentHostId == hostId else { return }
            let known = Set(sessions.map(\.id))
            sessions += page.sessions.filter { !known.contains($0.id) }
            hasMoreSessions = page.more
            Task { await store.save(page.sessions, host: hostId) }
        } catch {
            guard currentHostId == hostId else { return }
            connection = .failed(explain(error))
        }
    }

    /// Pull to refresh: the newest page now.
    func refresh() async {
        guard let hostId = currentHostId, let remote = remote(for: hostId) else { return }
        do {
            let page = try await remote.listSessions(limit: 50)
            guard currentHostId == hostId else { return }
            takeNewest(page, hostId: hostId)
            Task { await AgentCatalog.shared.refresh(hostId: hostId, host: remote, force: true) }
        } catch {
            guard currentHostId == hostId else { return }
            connection = .failed(explain(error))
        }
    }

    /// The watched list supplies the order the Mac actually accepted.
    func setPinned(_ pinned: Bool, _ session: SessionInfo, position: PinPosition? = nil) async {
        guard let remote, session.canPin, position == nil || session.canMovePin else { return }
        do {
            try await remote.pin(sessionId: session.id, pinned: pinned, position: position)
        } catch {
            pinFailure = PinFailure(pinned: pinned, moved: position != nil, message: RemoteError.isOffline(error) ? unreachable : error.localizedDescription)
        }
    }

    private var unreachable: String {
        guard let host, !host.isMac else { return String(localized: "The Mac isn't answering: it's asleep, offline, or Aeon isn't running on it.") }
        return String(localized: "\(host.word) isn't answering: it's offline, or aeond isn't running on it.")
    }

    /// What a failed connection means for the person, instead of the transport's words.
    private func explain(_ error: any Error) -> String {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("not paired") {
            guard let host, !host.isMac else { return String(localized: "The Mac has forgotten this iPhone. Scan a new QR code from the Aeon menu on the Mac.") }
            return String(localized: "\(host.word) has forgotten this iPhone. Run aeond pair on the server for a new QR code.")
        }
        if RemoteError.isOffline(error) {
            return unreachable
        }
        return text
    }

    /// Sessions that need the person or are busy, from what this phone knows. What the kept list
    /// says of running counts only once the Mac has answered: until then it may be hours old.
    func attention(for session: SessionInfo) -> SessionAttention {
        // What the Mac says waits, in sessions this app doesn't follow too (the Mac app's).
        if decisions.contains(where: { $0.sessionId == session.id }) { return .waiting }
        if let hostId = currentHostId, let model = sessionModels[Self.key(hostId, session.id)] {
            if model.unansweredPrompts > 0 || model.desktop?.waitingFor != nil { return .waiting }
            if model.phase != .idle || model.desktop?.busy == true { return .running }
        }
        guard connection == .connected else { return .none }
        if session.desktop?.waitingFor != nil { return .waiting }
        return session.running || session.desktop?.busy == true ? .running : .none
    }

    /// The last message to a session that didn't go, for its row.
    func unsent(for session: SessionInfo) -> String? {
        currentHostId.flatMap { sessionModels[Self.key($0, session.id)] }?.unsentText
    }

    /// The Mac is out of reach, rather than saying no.
    var isUnreachable: Bool {
        if case .failed(let message) = connection { return message == unreachable }
        return false
    }

    /// The session ran when the Mac was last heard from, and nothing is known of it since.
    func ranWhenLost(_ session: SessionInfo) -> Bool {
        guard connection != .connected, attention(for: session) == .none else { return false }
        return session.running || session.desktop?.busy == true
    }

    /// What a running session is doing, for its row: since when, and the tool it is in when the
    /// phone follows it.
    func activity(for session: SessionInfo) -> SessionActivity {
        let model = currentHostId.flatMap { sessionModels[Self.key($0, session.id)] }
        // The Mac's start first: the phone only knows when it first saw the turn.
        return SessionActivity(since: session.busySince ?? model?.busySince, tool: model?.currentToolText)
    }

    private static func key(_ hostId: String, _ sessionId: String) -> String {
        "\(hostId)|\(sessionId)"
    }

    func sessionModel(for route: SessionRoute) -> SessionModel? {
        let key = Self.key(route.hostId, route.sessionId)
        if let model = sessionModels[key] {
            use(key)
            return model
        }
        guard let remote = remote(for: route.hostId) else { return nil }
        let model = SessionModel(hostId: route.hostId, sessionId: route.sessionId, host: remote)
        model.pairedHost = hosts.first { $0.id == route.hostId }
        // A run the Mac has in the session is taken over: this phone's, from before the app was
        // closed, or another's.
        if route.hostId == currentHostId, let info = sessions.first(where: { $0.id == route.sessionId }) {
            model.seed(from: info)
        }
        sessionModels[key] = model
        use(key)
        return model
    }

    /// Notes a model as just used, and lets go of the least recently used idle ones over the limit.
    private func use(_ key: String) {
        modelUse.removeAll { $0 == key }
        modelUse.append(key)
        var excess = sessionModels.count - Self.keptModels
        for old in modelUse.dropLast() where excess > 0 {
            guard let model = sessionModels[old], model.isIdle, !model.hasQueued else { continue }
            sessionModels[old] = nil
            modelUse.removeAll { $0 == old }
            excess -= 1
        }
    }

    /// Messages written while the Mac was away, sent now that it is back.
    private func sendQueued(hostId: String) async {
        let queued = await store.queued(host: hostId)
        for sessionId in Set(queued.map(\.session)) {
            guard let model = sessionModel(for: SessionRoute(hostId: hostId, sessionId: sessionId, title: "")) else { continue }
            if let info = sessions.first(where: { $0.id == sessionId }) {
                model.seed(from: info)
            }
            await model.sendQueued()
        }
    }

    /// Starts the Mac's first agent in `folder` on the Mac shown and returns once it reports the new
    /// session's id.
    func startSession(in folder: String, prompt: String, mode: String?, choice: RunChoice) async throws -> SessionRoute {
        guard let hostId = currentHostId, let remote = remote(for: hostId) else { throw RemoteError(String(localized: "\(host?.word ?? "Mac") isn't connected")) }
        let asked = choice.request(in: ModelCatalog.shared.models(hostId: hostId))
        let run = try await remote.run(RunRequest(cwd: folder, prompt: prompt, permissionMode: mode, model: asked.model,
                                                  thinking: asked.thinking, effort: asked.effort, fast: asked.fast))
        // Relay the events: the first ones carry the session id, and the session
        // screen must still see all of them.
        let (events, relay) = AsyncThrowingStream<RunEvent, any Error>.makeStream()
        let sessionId: String = try await withCheckedThrowingContinuation { continuation in
            Task {
                var waiting = true
                do {
                    for try await event in run.events() {
                        relay.yield(event)
                        guard waiting else { continue }
                        switch event {
                        case .started(let id):
                            waiting = false
                            continuation.resume(returning: id)
                        case .failure(let message):
                            waiting = false
                            continuation.resume(throwing: RemoteError(message))
                        default:
                            break
                        }
                    }
                    relay.finish()
                    if waiting {
                        continuation.resume(throwing: RemoteError(String(localized: "\(AgentCatalog.shared.name(nil, hostId: hostId)) didn't start")))
                    }
                } catch {
                    relay.finish(throwing: error)
                    if waiting {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        let route = SessionRoute(hostId: hostId, sessionId: sessionId, title: String(prompt.prefix(60)))
        let model = SessionModel(hostId: hostId, sessionId: sessionId, host: remote)
        model.pairedHost = host
        // Every later message starts a run of its own: it keeps what was chosen here.
        model.mode = mode
        model.choice = choice
        model.attach(run, events: events)
        sessionModels[Self.key(hostId, sessionId)] = model
        use(Self.key(hostId, sessionId))
        return route
    }

    /// Starts a session of an agent with a host of its own (not the Mac's first) with its first
    /// message. The agent's host keeps it, as a session open on the Mac: the session's screen
    /// follows it and drives it as such.
    func startSession(of agent: String, in folder: String, prompt: String, mode: String?, choice: RunChoice) async throws -> SessionRoute {
        guard let hostId = currentHostId, let remote = remote(for: hostId) else { throw RemoteError(String(localized: "\(host?.word ?? "Mac") isn't connected")) }
        let asked = choice.request(in: ModelCatalog.shared.models(hostId: hostId, agent: agent))
        let sessionId = try await remote.start(agent: agent, cwd: folder, text: prompt, mode: mode, model: asked.model,
                                               effort: asked.effort)
        let model = SessionModel(hostId: hostId, sessionId: sessionId, host: remote, agent: agent)
        model.pairedHost = host
        sessionModels[Self.key(hostId, sessionId)] = model
        use(Self.key(hostId, sessionId))
        return SessionRoute(hostId: hostId, sessionId: sessionId, title: String(prompt.prefix(60)))
    }

    // MARK: Lifecycle

    func scenePhaseChanged(from oldPhase: ScenePhase, to newPhase: ScenePhase) async {
        if newPhase == .active {
            Task { await ClaudeSyncAutomation.runIfDue(app: self) }
        }
        // Back from the background, which iOS passes through `inactive` on the way to `active`.
        // Connections rarely survive a suspension: a dead one holds the chat's subscription and
        // the run until QUIC gives up on it. The phone may also have changed networks while
        // locked, which iroh can't see from here.
        guard oldPhase == .background, newPhase != .background else { return }
        await resume()
    }

    /// Starts the connections over after a sleep: the phone's suspension, the Mac's sleep.
    func resume() async {
        await node?.resetConnections()
        // What the chats know of Claude is from before: they say so until they catch up, on a
        // subscription begun now that the old connections are gone.
        for model in sessionModels.values {
            model.connectionDropped()
        }
        await node?.networkChanged()
    }
}
