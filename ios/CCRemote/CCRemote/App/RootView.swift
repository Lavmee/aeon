import CCRemoteCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var width
    /// A new session at launch, as a new chat in NewChat. Kept here, so that the chat stays open as
    /// the window changes width and the other layout takes over.
    @State private var chat = OpenChat.new(folder: nil)

    var body: some View {
        @Bindable var model = model
        Group {
            if model.hosts.isEmpty {
                NavigationStack {
                    PairingView()
                }
            } else if width == .regular {
                // The sessions beside the chat, as on iPad and in the desktop app.
                SessionSplit(chat: $chat)
            } else {
                // The chat over the sessions, in a drawer.
                SessionDrawer(chat: $chat)
            }
        }
        // Another Mac shown: its sessions, not the last one's.
        .onChange(of: model.currentHostId) {
            chat = .new(folder: nil)
        }
        .alert("Не удалось подключить Mac", isPresented: Binding(
            get: { model.pairingError != nil },
            set: { if !$0 { model.pairingError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.pairingError ?? "")
        }
        .onOpenURL { url in
            model.receive(url)
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            Task { await model.scenePhaseChanged(from: oldPhase, to: newPhase) }
        }
        .alert("Подключить ещё один Mac?", isPresented: $model.isConfirmingNewHost, presenting: model.pendingLink) { link in
            Button("Подключить") {
                Task { await model.pairPendingLink() }
            }
            Button("Отмена", role: .cancel) {
                model.pendingLink = nil
            }
        } message: { link in
            Text("«\(link.hostName ?? "Новый Mac")» добавится к вашим Mac; переключаться между ними можно над списком сессий.")
        }
    }
}
