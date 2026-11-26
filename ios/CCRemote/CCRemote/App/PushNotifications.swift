import CCRemoteCore
import SwiftUI
import UIKit
import UserNotifications

/// Push notifications from the Macs: a session that waits for a decision (a permission, Claude's
/// question, a plan) while nobody uses the Mac, and, unless turned off, a turn Claude finished that
/// nobody saw. The phone asks iOS for them and for its token, and gives every paired Mac the token;
/// each Mac sends its pushes to Apple itself. A push opens its session.
@MainActor @Observable
final class PushNotifications {
    static let shared = PushNotifications()

    /// Turned on here; iOS may still not allow them (`authorization`).
    private(set) var isOn = UserDefaults.standard.bool(forKey: onKey)
    /// Also when Claude finished a turn: on until turned off.
    private(set) var isFinishedOn = UserDefaults.standard.object(forKey: finishedKey) as? Bool ?? true
    /// What iOS allows.
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    /// Why the token didn't come, or a Mac wasn't told.
    private(set) var problem: String?
    /// A push was tapped: the session it is about, for the screen to open.
    var opened: SessionRoute?
    /// The session on screen: its pushes, while it is open, need not show.
    var onScreen: String?

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var token: String?
    private static let onKey = "push.on"
    private static let finishedKey = "push.finished"

    /// The Macs to tell come from the app.
    func attach(_ app: AppModel) {
        self.app = app
    }

    /// At launch: the token again while turned on, as it may change.
    func start() {
        Task {
            await refresh()
            if isOn, authorization == .authorized || authorization == .provisional {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    func refresh() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Asks iOS the first time, then takes the token. False when iOS doesn't allow them.
    @discardableResult
    func turnOn() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        await refresh()
        guard granted else { return false }
        setOn(true)
        UIApplication.shared.registerForRemoteNotifications()
        return true
    }

    /// Tells every Mac to stop.
    func turnOff() async {
        setOn(false)
        problem = nil
        for host in app?.hosts ?? [] {
            try? await app?.remote(for: host.id)?.setPush(nil)
        }
    }

    /// The Macs hear it at once: they decide which pushes go.
    func setFinishedOn(_ on: Bool) {
        isFinishedOn = on
        UserDefaults.standard.set(on, forKey: Self.finishedKey)
        Task { await tellMacs() }
    }

    func registered(_ deviceToken: Data) {
        token = deviceToken.map { String(format: "%02x", $0) }.joined()
        problem = nil
        Task { await tellMacs() }
    }

    func failed(_ error: any Error) {
        problem = "iOS не выдал адрес для уведомлений: \(error.localizedDescription)"
    }

    /// A Mac paired now hears where to push too.
    func tell(hostId: String) {
        Task { await tellMacs(only: hostId) }
    }

    private func tellMacs(only hostId: String? = nil) async {
        guard isOn, let token, let target = Self.target(token: token, finished: isFinishedOn), let app else { return }
        for host in app.hosts where hostId == nil || host.id == hostId {
            do {
                try await app.remote(for: host.id)?.setPush(target)
            } catch {
                // A Mac away now hears it the next time the app starts.
                problem = "«\(host.name)» не получил адрес для уведомлений: \(error.localizedDescription)"
            }
        }
    }

    private func setOn(_ on: Bool) {
        isOn = on
        UserDefaults.standard.set(on, forKey: Self.onKey)
    }

    /// Where pushes reach this app: its token, bundle, team, and APNs' environment; and which of
    /// them it takes.
    private static func target(token: String, finished: Bool) -> PushTarget? {
        guard let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
              let topic = Bundle.main.bundleIdentifier
        else { return nil }
        let team = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return PushTarget(token: token, topic: topic, team: team, sandbox: isSandbox, finished: finished)
    }

    /// A build signed for development (from Xcode) takes pushes from APNs' development servers: its
    /// provisioning profile says so. An App Store build has none.
    private static let isSandbox: Bool = {
        #if targetEnvironment(simulator)
        // The simulator has no profile and takes development pushes.
        true
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url)
        else { return false }
        // The profile is a signed plist; its XML is there as it is.
        let text = String(decoding: data, as: UTF8.self)
        guard let key = text.range(of: "<key>aps-environment</key>") else { return true }
        let rest = text[key.upperBound...].drop { $0.isWhitespace }
        return rest.hasPrefix("<string>development</string>")
        #endif
    }()
}

/// What only an app delegate hears: the push token, and pushes shown or tapped.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        PushNotifications.shared.start()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushNotifications.shared.registered(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PushNotifications.shared.failed(error)
    }

    // iOS calls these on a queue of its own. The handlers go back on the main thread: UIKit
    // updates the app's snapshot in them, and asserts it is there (their async forms ended on a
    // background thread, and the app crashed when a push was tapped).

    /// In the app: shown, unless it is about the session on screen, which shows it already.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let session = notification.request.content.userInfo["session"] as? String
        nonisolated(unsafe) let done = completionHandler
        DispatchQueue.main.async {
            let onScreen = MainActor.assumeIsolated { PushNotifications.shared.onScreen }
            done(session != nil && session == onScreen ? [] : [.banner, .list, .sound])
        }
    }

    /// Tapped: its session opens.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        var route: SessionRoute?
        if let host = content.userInfo["host"] as? String, let session = content.userInfo["session"] as? String, !session.isEmpty {
            route = SessionRoute(hostId: host, sessionId: session, title: content.title)
        }
        nonisolated(unsafe) let done = completionHandler
        DispatchQueue.main.async { [route] in
            if let route {
                MainActor.assumeIsolated { PushNotifications.shared.opened = route }
            }
            done()
        }
    }
}
