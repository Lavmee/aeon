import AeonCore
import AeonPush
import SwiftUI
import UIKit
import UserNotifications

/// Push notifications from the Macs: a session that waits for a decision (a permission, Claude's
/// question, a plan) while nobody uses the Mac, and, unless turned off, a turn Claude finished that
/// nobody saw. The phone asks iOS for them and for its token. A push opens its session.
///
/// A build with a push relay (`relay`) registers the token there, one handle per Mac, and gives
/// each Mac only its handle and a key of its own: the Mac pushes through the relay with words sealed
/// by that key, which the notification service extension opens. A build without one gives every
/// Mac the token, and each Mac sends its pushes to Apple itself with its own APNs key.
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
    private static let handlesKey = "push.relayHandles"

    /// The push relay this build registers with (`AEON_PUSH_RELAY_HOST` in `Signing.xcconfig`).
    static let relay = (Bundle.main.object(forInfoDictionaryKey: "AeonPushRelayHost") as? String).flatMap(PushRelayClient.init(host:))
    /// The keys the Macs seal the relay's pushes with, in the keychain group the extension shares.
    private static let keys = (Bundle.main.object(forInfoDictionaryKey: "AeonPushKeychainGroup") as? String).map(PushKeys.init(group:))
    /// A handle is made again after this long, so that one the relay stopped taking (revoked, or
    /// its key changed) is replaced the next day the app opens; the relay keeps one 180 days.
    private static let handleLife: TimeInterval = 24 * 3600

    /// The relay's handle for a Mac, with the token it was made of and when.
    private struct RelayHandle: Codable {
        let handle: String
        let token: String
        let made: Date
    }

    /// The handles, by Mac.
    private var relayHandles: [String: RelayHandle] {
        get {
            UserDefaults.standard.data(forKey: Self.handlesKey).flatMap { try? JSONDecoder().decode([String: RelayHandle].self, from: $0) } ?? [:]
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.handlesKey)
        }
    }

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

    /// Tells every Mac to stop. The relay takes back this phone's handles too, and the keys go:
    /// turned on again, every Mac gets new ones.
    func turnOff() async {
        setOn(false)
        problem = nil
        for host in app?.hosts ?? [] {
            try? await app?.remote(for: host.id)?.setPush(nil)
        }
        let handles = relayHandles
        relayHandles = [:]
        Self.keys?.forgetAll()
        if let relay = Self.relay {
            for entry in handles.values {
                try? await relay.revoke(handle: entry.handle)
            }
        }
    }

    /// A Mac unpaired: the relay stops taking its handle for this phone, and the Mac's key goes, so
    /// that it can push here no more even if it kept them.
    func forgot(hostId: String) {
        var handles = relayHandles
        let entry = handles.removeValue(forKey: hostId)
        relayHandles = handles
        Self.keys?.forget(host: hostId)
        if let relay = Self.relay, let entry {
            Task { try? await relay.revoke(handle: entry.handle) }
        }
    }

    /// The relay's handles made anew and given to every Mac: a Mac said the one it had is gone.
    func renew() async {
        relayHandles = [:]
        await tellMacs()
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
        problem = String(localized: "iOS didn't provide an address for notifications: \(error.localizedDescription)")
    }

    /// A Mac paired now hears where to push too.
    func tell(hostId: String) {
        Task { await tellMacs(only: hostId) }
    }

    private func tellMacs(only hostId: String? = nil) async {
        guard isOn, let token, let app else { return }
        let hosts = app.hosts.filter { hostId == nil || $0.id == hostId }
        if let relay = Self.relay {
            await tellThroughRelay(relay, token: token, hosts: hosts, app: app)
            return
        }
        guard let target = Self.target(token: token, finished: isFinishedOn) else { return }
        for host in hosts {
            do {
                try await app.remote(for: host.id)?.setPush(target)
            } catch {
                // A Mac away now hears it the next time the app starts.
                problem = String(localized: "“\(host.name)” didn't get the notification address: \(error.localizedDescription)")
            }
        }
    }

    /// Each Mac gets the relay's handle for it and its own key. Handles are registered for the Macs
    /// that have none, or one of another token, or one a day old; the rest are given again as kept.
    private func tellThroughRelay(_ relay: PushRelayClient, token: String, hosts: [PairedHost], app: AppModel) async {
        guard let keys = Self.keys else { return }
        var handles = relayHandles
        let stale = hosts.filter { host in
            guard let entry = handles[host.id] else { return true }
            return entry.token != token || -entry.made.timeIntervalSinceNow > Self.handleLife
        }
        if !stale.isEmpty {
            do {
                let made = try await relay.register(token: token, sandbox: Self.isSandbox, hosts: stale.map(\.id))
                for host in stale {
                    if let handle = made[host.id.lowercased()] {
                        handles[host.id] = RelayHandle(handle: handle, token: token, made: .now)
                    }
                }
                relayHandles = handles
            } catch {
                // Handles kept from before still work: the Macs with one keep it.
                problem = String(localized: "The notification server didn't answer: \(error.localizedDescription)")
            }
        }
        for host in hosts {
            guard let entry = handles[host.id], entry.token == token else { continue }
            guard let key = keys.makeKey(for: host.id) else {
                problem = String(localized: "The notification key wasn't saved to the Keychain")
                return
            }
            let target = PushTarget(relay: PushRelay(url: relay.url.absoluteString, handle: entry.handle, key: key.base64EncodedString()), finished: isFinishedOn,
                                    language: Self.language)
            do {
                try await app.remote(for: host.id)?.setPush(target)
            } catch {
                problem = String(localized: "“\(host.name)” didn't get the notification address: \(error.localizedDescription)")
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
        return PushTarget(token: token, topic: topic, team: team, sandbox: isSandbox, finished: finished, language: language)
    }

    /// The phone's language, for the words of the pushes the Mac writes itself (the relay's own come
    /// from this app's catalog): the one the app shows itself in, as the app may have fewer than iOS.
    private static var language: String? {
        Bundle.main.preferredLocalizations.first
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
