import AppKit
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = Self.model else { return }
        UNUserNotificationCenter.current().delegate = self
        notifier = Notifier(model: model)
        // The list of the shown Mac, whatever window is open; again when another is shown.
        Task {
            while !Task.isCancelled {
                let shown = model.currentHostId
                await model.watchSessions()
                if model.currentHostId == shown {
                    try? await Task.sleep(for: .seconds(1))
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
