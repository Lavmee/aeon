import Foundation

/// The `aeon://pair?id=…&token=…&name=…&os=…` link shown as a QR code by the Mac, or printed by
/// `aeond pair` on a server.
public struct PairingLink: Sendable, Hashable {
    public let hostId: String
    public let token: String
    public let hostName: String?
    /// The daemon's system (`linux`); none from a daemon older than the field, which ran on a Mac.
    public let os: String?
    /// What the Mac app sent the menu bar app on its own Mac, which hands the link back with it:
    /// a link with the app's own nonce is this Mac's, asked for a moment ago.
    public let nonce: String?

    public var isMac: Bool { os == nil || os == "macos" }

    public init?(_ text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "aeon", components.host == "pair"
        else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let id = value("id"), id.count == 64, id.allSatisfy(\.isHexDigit), let token = value("token") else {
            return nil
        }
        hostId = id
        self.token = token
        hostName = value("name")
        os = value("os")
        nonce = value("nonce")
    }
}
