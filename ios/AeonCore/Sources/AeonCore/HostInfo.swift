import Foundation

public struct HostInfo: Sendable, Hashable {
    public let name: String
    public let daemonVersion: String
    public let paired: Bool
}
