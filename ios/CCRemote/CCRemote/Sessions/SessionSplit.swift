import SwiftUI

/// On a wide screen, the sessions stay open beside the chat, as in iPad's own apps; the system's
/// button over them hides them and brings them back.
struct SessionSplit: View {
    @Binding var chat: OpenChat

    var body: some View {
        NavigationSplitView {
            SessionListMenu(current: chat) { chat = $0 }
                .navigationSplitViewColumnWidth(320)
        } detail: {
            NavigationStack {
                OpenChatView(chat: $chat)
            }
            .id(chat.id)
        }
        .navigationSplitViewStyle(.balanced)
    }
}
