import Foundation

/// Name this device shows up under in the Mac's device list.
enum DeviceName {
    private static let key = "deviceName"

    static var current: String {
        get { UserDefaults.standard.string(forKey: key) ?? fallback }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Until one is given: the kind of phone, or the Mac's own name ("MacBook Pro Samuel").
    private static var fallback: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        "iPhone"
        #endif
    }
}
