import Foundation

/// A Mac or a server this phone is paired with, saved in the Keychain.
struct PairedHost: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    /// The daemon's system (`linux`); none for one paired before the field, all of which were Macs.
    var os: String?
    /// The Mac the Mac app runs on, paired through its menu bar app.
    var isThisMac: Bool?

    var isMac: Bool { os == nil || os == "macos" }

    /// How the app's sentences name it: "Mac", or a server by its own name. Both read as they are,
    /// with no article and, in Russian, in every case: "can't reach Mac", "can't reach Annex".
    var word: String { isMac ? "Mac" : name }
}
