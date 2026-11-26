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
        // Another Mac shown: its sessions, not the last one's; or the session of a push from it.
        .onChange(of: model.currentHostId) {
            if chat.route?.hostId != model.currentHostId {
                chat = .new(folder: nil)
            }
        }
        // A push tapped: its session, on its Mac; at launch too, when the tap started the app.
        .onChange(of: PushNotifications.shared.opened, initial: true) { _, route in
            guard let route, model.hosts.contains(where: { $0.id == route.hostId }) else { return }
            PushNotifications.shared.opened = nil
            chat = .session(route)
            model.select(hostId: route.hostId)
        }
        .onChange(of: chat, initial: true) { _, chat in
            PushNotifications.shared.onScreen = chat.sessionId
        }
        .alert("Не удалось подключить", isPresented: Binding(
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
        .alert(model.pendingLink?.isMac == false ? "Подключить сервер?" : "Подключить ещё один Mac?", isPresented: $model.isConfirmingNewHost, presenting: model.pendingLink) { link in
            Button("Подключить") {
                Task { await model.pairPendingLink() }
            }
            Button("Отмена", role: .cancel) {
                model.pendingLink = nil
            }
        } message: { link in
            Text("«\(link.hostName ?? (link.isMac ? "Новый Mac" : "Сервер"))» добавится к остальным; переключаться между ними можно над списком сессий.")
        }
    }
}
