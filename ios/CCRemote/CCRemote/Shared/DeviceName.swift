import Foundation

/// Name this phone shows up under in the Mac's device list.
enum DeviceName {
    private static let key = "deviceName"

    static var current: String {
        get { UserDefaults.standard.string(forKey: key) ?? "iPhone" }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
