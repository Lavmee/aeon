import Foundation

/// A Mac this phone is paired with, saved in the Keychain.
struct PairedHost: Codable, Equatable, Identifiable {
    let id: String
    let name: String
}
