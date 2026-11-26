import SwiftUI

struct SessionView: View {
    @Environment(AppModel.self) private var app
    let route: SessionRoute

    var body: some View {
        if let model = app.sessionModel(for: route) {
            let listed = route.hostId == app.currentHostId ? app.sessions.first { $0.id == route.sessionId } : nil
            SessionChatView(model: model, title: listed?.displayTitle ?? route.title)
        } else {
            ContentUnavailableView("\(app.hosts.first { $0.id == route.hostId }?.word ?? "Mac") не подключён", systemImage: "laptopcomputer.slash")
        }
    }
}
