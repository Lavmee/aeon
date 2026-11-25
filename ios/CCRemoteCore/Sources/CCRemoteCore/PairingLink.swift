import Foundation

/// The `ccremote://pair?id=…&token=…&name=…` link shown as a QR code by the Mac.
public struct PairingLink: Sendable, Hashable {
    public let hostId: String
    public let token: String
    public let hostName: String?

    public init?(_ text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "ccremote", components.host == "pair"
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
    }
}
