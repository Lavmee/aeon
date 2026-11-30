import AeonCore
import AppKit
import Observation
import SwiftUI
import UserNotifications

/// What the Mac app does with no window open: it keeps the session list current, so that the menu
/// bar and the notifications tell what waits, and it answers a notification's buttons.
@MainActor
final class MacApp: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The app's one model, given by the app as it starts.
    static var model: AppModel?
    /// Brings the main window, opening it if closed: set by a view that can.
    static var openMainWindow: (() -> Void)?

    private var notifier: Notifier?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Links are taken here, before SwiftUI gives them to one of the windows: one without a
        // handler (the pairing window) would drop them, and with no window open there is none.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(open(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    /// A pairing link, pasted or from Aeon in the menu bar, or a session's link: to the model,
    /// whatever window is open, with the main window in front. The menu bar app's answer to the
    /// pairing window's own request leaves that window in front.
    @objc private func open(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let model = Self.model, let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text) else { return }
        let answersThisMac = PairingLink(text)?.nonce.map { $0 == model.thisMacNonce } ?? false
        model.receive(url)
        NSApp.activate()
        if !answersThisMac {
            Self.openMainWindow?()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = Self.model else { return }
        UNUserNotificationCenter.current().delegate = self
        notifier = Notifier(model: model)
        // The list of the shown Mac, whatever window is open; again when another is shown. The
        // stream waits for the Mac's next change, which may be long in coming, so it is cancelled
        // when another Mac is shown, as the iPhone's list cancels it on leaving.
        Task {
            while !Task.isCancelled {
                let shown = model.currentHostId
                let watching = Task { await model.watchSessions() }
                await Self.shownMacChanges(from: shown, in: model)
                watching.cancel()
            }
        }
    }

    /// Returns once the app shows another Mac than `hostId`, or none.
    private static func shownMacChanges(from hostId: String?, in model: AppModel) async {
        while model.currentHostId == hostId {
            await withCheckedContinuation { (changed: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = model.currentHostId
                } onChange: {
                    changed.resume()
                }
            }
        }
    }

    /// The menu bar keeps the app: a closed window doesn't quit it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Shows a session in the main window, in front.
    static func open(_ route: SessionRoute) {
        model?.select(hostId: route.hostId)
        model?.opening = route
        NSApp.activate()
        openMainWindow?()
    }

    // MARK: Notifications

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        let action = response.actionIdentifier
        await MainActor.run {
            guard let place = Notifier.Place(id) else { return }
            switch action {
            case Notifier.allow, Notifier.deny:
                notifier?.answer(place, allow: action == Notifier.allow)
            default:
                Self.open(SessionRoute(hostId: place.hostId, sessionId: place.sessionId, title: ""))
            }
        }
    }
}
