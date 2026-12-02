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
        /// The Mac's own Claude waits in its turn for the person there: a permission, a question,
        /// a dialog.
        case macWaiting
        /// Between turns of this phone's run, Claude waits for work it left in the background: it
        /// answers its end with a turn of its own, and takes messages meanwhile.
        case background
        case offline
    }

    let kind: Kind
    let text: String
    /// When the current run started, for the elapsed time.
    let since: Date?
}
