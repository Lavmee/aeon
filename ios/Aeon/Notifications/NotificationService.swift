import AeonPush
import UserNotifications

/// Puts the words of a push that came through the push relay in place of the relay's own: the Mac
/// sealed them with this phone's key for that Mac, which the app keeps in the keychain group the two
/// share. A push it can't open (no key, another key) shows as the relay sent it; a push straight
/// from a Mac, with its words in the clear, passes as it came.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        contentHandler(Self.opened(request.content))
    }

    private static func opened(_ content: UNNotificationContent) -> UNNotificationContent {
        guard let host = content.userInfo["host"] as? String,
              let sealed = content.userInfo["sealed"] as? String,
              let group = Bundle.main.object(forInfoDictionaryKey: "AeonPushKeychainGroup") as? String,
              let key = PushKeys(group: group).key(for: host),
              let words = PushSeal.open(sealed, key: key),
              let opened = content.mutableCopy() as? UNMutableNotificationContent
        else { return content }
        opened.title = words.title
        opened.body = words.body
        // Grouped by session, and the session opens when it is tapped, as with a Mac's own pushes.
        opened.threadIdentifier = words.session
        opened.userInfo["session"] = words.session
        return opened
    }
}
