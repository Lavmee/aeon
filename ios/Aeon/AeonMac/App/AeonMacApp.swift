import AppKit
import SwiftUI

@main
struct AeonMacApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            List(model.sessions, id: \.id) { session in
                Text(verbatim: session.title ?? session.id)
            }
            .environment(model)
            .onOpenURL { model.receive($0) }
            .task { await model.watchSessions() }
            // A Mac's connections don't live through its sleep: start them over on waking.
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                Task { await model.resume() }
            }
        }
    }
}
