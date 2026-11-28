import Foundation

/// This phone's address at Apple's push service, for the Mac to send it push notifications: its
/// own token, for a Mac with the developer's key, or a push relay's handle (`relay`), and then no
/// token, app or team. Mirrors `PushTarget` in `proto/src/lib.rs`.
public struct PushTarget: Encodable, Sendable, Hashable {
    /// The device token, in hex.
    public let token: String?
    /// The app's bundle id.
    public let topic: String?
    /// The developer team the app is signed by: the Mac signs pushes with that team's key.
    public let team: String?
    /// A build from Xcode, which APNs' development environment serves.
    public let sandbox: Bool
    /// Also a push when Claude finishes a turn nobody sees, besides the decisions waiting.
    public let finished: Bool?
    /// Pushes go through this relay rather than straight from the Mac to APNs.
    public let relay: PushRelay?
    /// The phone's language (`ru`, `en-GB`), for the words of the pushes the Mac writes itself.
    public let language: String?

    public init(token: String?, topic: String?, team: String?, sandbox: Bool, finished: Bool? = nil, relay: PushRelay? = nil,
                language: String? = nil) {
        self.token = token
        self.topic = topic
        self.team = team
        self.sandbox = sandbox
        self.finished = finished
        self.relay = relay
        self.language = language
    }

    /// Through a relay: the Mac learns no token.
    public init(relay: PushRelay, finished: Bool?, language: String? = nil) {
        self.init(token: nil, topic: nil, team: nil, sandbox: false, finished: finished, relay: relay, language: language)
    }
}

/// A push relay for this phone and one Mac. Mirrors `PushRelay` in `proto/src/lib.rs`; the relay's
/// own API is in `proto/src/push.rs`.
public struct PushRelay: Encodable, Sendable, Hashable {
    /// The relay's address, `https://…`.
    public let url: String
    /// What the relay made of this phone's token for this Mac.
    public let handle: String
    /// 32 bytes in base64, this phone's for this Mac: the Mac seals what a push says with it, for
    /// the phone to open and the relay not.
    public let key: String

    public init(url: String, handle: String, key: String) {
        self.url = url
        self.handle = handle
        self.key = key
    }
}
