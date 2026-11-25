import Foundation

/// What the session is doing, for the line over the composer.
struct SessionStatus: Equatable {
    enum Kind: Equatable {
        case starting
        case working
        case waiting
        /// Claude works on the Mac in a run this phone didn't start.
        case macBusy
        /// The Mac's own Claude (a session open there) runs a turn; the phone can stop it.
        case macWorking
        case offline
    }

    let kind: Kind
    let text: String
    /// When the current run started, for the elapsed time.
    let since: Date?
}
