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
