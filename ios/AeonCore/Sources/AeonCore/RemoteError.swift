import AeonFFI
import Foundation

/// An error with a message meant for people.
public struct RemoteError: LocalizedError, Sendable {
    public let message: String
    /// The Mac or server is older than the app: what was asked of it, it can't do.
    public let isOutdated: Bool

    public init(_ message: String) {
        self.init(message, isOutdated: false)
    }

    private init(_ message: String, isOutdated: Bool) {
        self.message = message
        self.isOutdated = isOutdated
    }

    public var errorDescription: String? { message }

    /// A Mac or a server older than the app: it closes the stream on a request it doesn't know.
    static var outdated: RemoteError {
        RemoteError(String(localized: "Update Aeon on the Mac or aeond on the server", bundle: .module), isOutdated: true)
    }

    /// The Rust layer's errors print as `Failed(message: …)`; keep only the message.
    static func wrap(_ error: any Error) -> any Error {
        if let core = error as? CoreError, case .Failed(let message) = core {
            return RemoteError(message)
        }
        return error
    }
}
