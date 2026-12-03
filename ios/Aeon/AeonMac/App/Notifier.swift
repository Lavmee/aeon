import AeonCore
import AppKit
import Foundation
import Observation
import UserNotifications

/// The Mac app's notifications, from what the Mac says: a decision Claude waits on, with Allow
/// and Deny for a plain one; a session that finished or stopped with an error. They come while the
/// app runs, in the menu bar too, and only while it isn't in front. A decision answered anywhere
/// takes its notification away.
@MainActor
final class Notifier {
    static let allow = "allow"
    static let deny = "deny"
    private static let decisionCategory = "decision"
    private static let questionCategory = "question"

    /// Which settings turn which notifications on.
    enum Setting {
        static let decisions = "notify.decisions"
        static let finished = "notify.finished"
        static let errors = "notify.errors"
    }

    /// Where a notification is about: its id.
    struct Place {
        let hostId: String
        let sessionId: String
        let requestId: String?

        init(hostId: String, sessionId: String, requestId: String?) {
            self.hostId = hostId
            self.sessionId = sessionId
            self.requestId = requestId
        }

        init?(_ id: String) {
            let parts = id.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { return nil }
            self.init(hostId: parts[0], sessionId: parts[1], requestId: parts[2].isEmpty ? nil : parts[2])
        }

        var id: String { "\(hostId)|\(sessionId)|\(requestId ?? "")" }
    }

    private let model: AppModel
    private let center = UNUserNotificationCenter.current()
    /// The decisions told: their notifications go when they no longer wait.
    private var told: Set<String> = []
    /// Whether each session worked when last seen, and its last error, to tell what changed.
    private var busy: [String: Bool] = [:]
    private var errors: [String: String] = [:]

    init(model: AppModel) {
        self.model = model
        UserDefaults.standard.register(defaults: [Setting.decisions: true, Setting.finished: true, Setting.errors: true])
        let allow = UNNotificationAction(identifier: Self.allow, title: String(localized: "Allow"))
        let deny = UNNotificationAction(identifier: Self.deny, title: String(localized: "Deny"), options: .destructive)
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.decisionCategory, actions: [deny, allow], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.questionCategory, actions: [], intentIdentifiers: []),
        ])
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge]) }
        follow()
    }

    /// Answers a decision from its notification, wherever it waits.
    func answer(_ place: Place, allow: Bool) {
        guard let decision = model.decisions.first(where: { $0.sessionId == place.sessionId && $0.request.requestId == place.requestId }),
              let remote = model.remote(for: place.hostId) else { return }
        Task {
            try? await remote.reply(allow ? .allow : .deny(message: nil), to: decision)
        }
    }

    /// Looks again whenever what it reads changes.
    private func follow() {
        withObservationTracking {
            _ = model.decisions
            _ = model.sessions
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.update()
                self?.follow()
            }
        }
        update()
    }

    private func update() {
        guard let hostId = model.currentHostId else { return }
        let defaults = UserDefaults.standard
        let quiet = NSAppIsActive.now

        let waiting = Dictionary(model.decisions.map { (Place(hostId: hostId, sessionId: $0.sessionId, requestId: $0.request.requestId).id, $0) },
                                 uniquingKeysWith: { a, _ in a })
        let settled = told.subtracting(waiting.keys)
        if !settled.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: Array(settled))
            told.subtract(settled)
        }
        for (id, decision) in waiting where !told.contains(id) {
            told.insert(id)
            guard defaults.bool(forKey: Setting.decisions), !quiet else { continue }
            let agent = model.sessions.first { $0.id == decision.sessionId }?.agent
            post(id: id, title: decision.title ?? AgentCatalog.shared.name(agent, hostId: hostId), subtitle: decision.request.tool.name,
                 body: Self.what(decision.request), category: Self.isPlain(decision.request) ? Self.decisionCategory : Self.questionCategory)
        }

        for session in model.sessions {
            let works = session.running || session.desktop?.busy == true
            let was = busy.updateValue(works, forKey: session.id)
            let place = Place(hostId: hostId, sessionId: session.id, requestId: nil).id
            if was == true, !works, session.lastError == nil, defaults.bool(forKey: Setting.finished), !quiet {
                post(id: place, title: session.displayTitle, subtitle: nil, body: String(localized: "Finished"), category: nil)
            }
            if let error = session.lastError, errors[session.id] != error {
                let first = errors[session.id] == nil && was == nil
                errors[session.id] = error
                if !first, defaults.bool(forKey: Setting.errors), !quiet {
                    post(id: place, title: session.displayTitle, subtitle: String(localized: "Stopped by an error"), body: error, category: nil)
                }
            }
        }
    }

    /// The agent asks only to run something, not a question or a plan: Allow and Deny answer it.
    private static func isPlain(_ request: PermissionRequest) -> Bool {
        request.ask.kind == .permission && request.ask.allows && request.ask.denies
    }

    /// The command, the file, or what the agent says it is about.
    private static func what(_ request: PermissionRequest) -> String {
        request.tool.subject?.line ?? request.description ?? ""
    }

    private func post(id: String, title: String, subtitle: String?, body: String, category: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle { content.subtitle = subtitle }
        content.body = body
        content.sound = .default
        if let category { content.categoryIdentifier = category }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}

/// Whether the app is in front: then the window shows what a notification would.
@MainActor
private enum NSAppIsActive {
    static var now: Bool { NSApplication.shared.isActive }
}
