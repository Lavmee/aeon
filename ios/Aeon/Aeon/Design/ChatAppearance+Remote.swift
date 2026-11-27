import ForeskoChatSDK

extension ChatAppearance {
    /// The SDK's own look, as NewChat has it, with what a Claude Code session needs: Claude's
    /// answers wide enough for code and lists, and no time under each of them. Your messages are
    /// custom views.
    static let remote: ChatAppearance = {
        var appearance = ChatAppearance.standard
        appearance.bubbles.incomingMaxWidth = 560
        appearance.bubbles.showsTime = false
        appearance.shortHistory = .bottom
        return appearance
    }()
}
