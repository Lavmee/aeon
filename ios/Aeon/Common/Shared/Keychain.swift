import Foundation
import OSLog
import Security

/// Small generic-password store for this device's key and the paired Macs.
enum Keychain {
    enum Item: String {
        case secretKey = "secret-key"
        /// The one Mac of earlier versions; read once and moved to `hosts`.
        case host = "paired-host"
        /// Every Mac this phone is paired with.
        case hosts = "paired-hosts"
    }

    private static let service = "tech.annexflow.aeon"

    static func data(for item: Item) -> Data? {
        var query = baseQuery(item)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func string(for item: Item) -> String? {
        data(for: item).map { String(decoding: $0, as: UTF8.self) }
    }

    static func set(_ data: Data, for item: Item) {
        delete(item)
        var query = baseQuery(item)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        // A key that isn't kept makes the device a new one to every Mac at the next launch: say why.
        if status != errSecSuccess {
            Logger(subsystem: "tech.annexflow.aeon", category: "keychain")
                .error("Keeping \(item.rawValue, privacy: .public) failed: \(status)")
        }
    }

    static func set(_ string: String, for item: Item) {
        set(Data(string.utf8), for: item)
    }

    static func delete(_ item: Item) {
        SecItemDelete(baseQuery(item) as CFDictionary)
    }

    private static func baseQuery(_ item: Item) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
        ]
        #if os(macOS)
        // The keychain that works as the iPhone's does: without it the Mac's file keychain asks
        // for access again after every new build, and takes no `kSecAttrAccessible`.
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }
}
