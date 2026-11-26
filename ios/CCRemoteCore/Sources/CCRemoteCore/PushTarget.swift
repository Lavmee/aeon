import Foundation

/// This phone's address at Apple's push service, for the Mac to send it push notifications.
/// Mirrors `PushTarget` in `proto/src/lib.rs`.
public struct PushTarget: Encodable, Sendable, Hashable {
    /// The device token, in hex.
    public let token: String
    /// The app's bundle id.
    public let topic: String
    /// The developer team the app is signed by: the Mac signs pushes with that team's key.
    public let team: String
    /// A build from Xcode, which APNs' development environment serves.
    public let sandbox: Bool
    /// Also a push when Claude finishes a turn nobody sees, besides the decisions waiting.
    public let finished: Bool?

    public init(token: String, topic: String, team: String, sandbox: Bool, finished: Bool? = nil) {
        self.token = token
        self.topic = topic
        self.team = team
        self.sandbox = sandbox
        self.finished = finished
    }
}
