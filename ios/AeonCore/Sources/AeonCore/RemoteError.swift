import AeonFFI
import Foundation

/// An error with a message meant for people.
public struct RemoteError: LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }

    /// A Mac or a server older than the app: it closes the stream on a request it doesn't know.
    static var outdated: RemoteError {
        RemoteError(String(localized: "Update Aeon on the Mac or aeond on the server", bundle: .module))
    }

    /// The Rust layer's errors print as `Failed(message: …)`; keep only the message.
    static func wrap(_ error: any Error) -> any Error {
        if let core = error as? CoreError, case .Failed(let message) = core {
            return RemoteError(message)
        }
        return error
    }
}
