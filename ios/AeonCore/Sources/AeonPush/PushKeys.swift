import Foundation
import Security

/// This phone's keys for the pushes of each paired Mac, one per Mac: the app makes them and gives
/// each Mac its own, and the notification service extension opens the pushes with them. They live
/// in a keychain group the app and the extension share (`keychain-access-groups` in both
/// entitlements), readable once the phone has been unlocked after a restart, as pushes come to a
/// locked phone.
public struct PushKeys: Sendable {
    /// `TEAMID.<bundle id>.push`, from the Info.plist of the app and of the extension alike.
    public let group: String

    private static let service = "push-keys"

    public init(group: String) {
        self.group = group
    }

    /// The key kept for the Mac, if any.
    public func key(for host: String) -> Data? {
        var query = base(host)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// The Mac's key, made now if it has none; nil when the keychain won't keep it, and then the
    /// extension couldn't read it either.
    public func makeKey(for host: String) -> Data? {
        if let key = key(for: host) { return key }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let key = Data(bytes)
        var query = base(host)
        query[kSecValueData as String] = key
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess ? key : nil
    }

    public func forget(host: String) {
        SecItemDelete(base(host) as CFDictionary)
    }

    public func forgetAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: group,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func base(_ host: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: host,
            kSecAttrAccessGroup as String: group,
        ]
    }
}
