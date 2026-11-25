import CCRemoteCore
import Foundation

/// Claude asking to use a tool, shown as a card with Allow and Deny until answered.
struct PermissionPrompt: Hashable, Sendable {
    enum Answer: Hashable, Sendable {
        case allowed
        case denied
        /// The run ended before anyone answered.
        case expired
        /// Left to the person at the Mac, where the session shows its own dialog.
        case passedToMac
        /// Settled at the Mac (or by another phone), or no longer waiting there.
        case resolvedOnMac
    }

    let request: PermissionRequest
    var answer: Answer?
}
