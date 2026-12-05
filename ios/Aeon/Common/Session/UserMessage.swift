import Foundation

/// What you wrote, drawn by the app as a light bubble rather than the chat's accent one.
struct UserMessage: Hashable, Sendable {
    enum State: Hashable, Sendable {
        /// On its way to the Mac.
        case sending
        /// Written while the Mac was away; goes when it is back.
        case queued
        /// The Mac started Claude with it.
        case sent
        /// Sent while Claude works: it waits on the Mac for the turn to end, and may be taken
        /// back or changed until then.
        case waiting
        /// Sent into the turn under way: Claude reads it after the tool calls running, and it can
        /// no longer be changed or taken back.
        case steering
        /// Taken back before Claude read it.
        case withdrawn
        /// Claude's transcript has it.
        case delivered
        case failed
    }

    let text: String
    var state: State
    /// The pictures that came with it in the transcript; files sent from the phone are named in
    /// the text.
    var pictures: [LinePicture] = []
}
