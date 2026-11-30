import AeonChat

extension ChatAppearance {
    /// The chat's own look (ForeskoChatSDK's in the official build, as NewChat has it; the open
    /// chat's in any other), with what a Claude Code session needs: Claude's answers wide enough for
    /// code and lists, and no time under each of them. Your messages are custom views.
    static let remote: ChatAppearance = {
        var appearance = ChatAppearance.standard
        appearance.bubbles.incomingMaxWidth = 560
        appearance.bubbles.showsTime = false
        appearance.shortHistory = .bottom
        return appearance
    }()
}
