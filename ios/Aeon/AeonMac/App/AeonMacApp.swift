import AppKit
import SwiftUI

@main
struct AeonMacApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window(Text(verbatim: "Aeon"), id: "main") {
            MainWindow()
                .environment(model)
                .frame(minWidth: 760, minHeight: 480)
                .onOpenURL { model.receive($0) }
                .alert("Couldn't Connect", isPresented: Binding(
                    get: { model.pairingError != nil },
                    set: { if !$0 { model.pairingError = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.pairingError ?? "")
                }
                .alert("Connect Another Mac?", isPresented: Binding(get: { model.isConfirmingNewHost }, set: { model.isConfirmingNewHost = $0 }),
                       presenting: model.pendingLink) { _ in
                    Button("Connect") { Task { await model.pairPendingLink() } }
                    Button("Cancel", role: .cancel) { model.pendingLink = nil }
                } message: { link in
                    Text("“\(link.hostName ?? String(localized: "New Mac"))” will join the others; you can switch between them above the session list.")
                }
                // The list stays current while the app runs, whichever window is in front.
                .task(id: model.currentHostId) { await model.watchSessions() }
                // A Mac's connections don't live through its sleep: start them over on waking.
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    Task { await model.resume() }
                }
        }
        .defaultSize(width: 1280, height: 800)

        // A session in a window of its own.
        WindowGroup("Session", for: SessionRoute.self) { $route in
            if let route {
                SessionWindow(route: route)
                    .environment(model)
                    .frame(minWidth: 560, minHeight: 420)
            }
        }
        .defaultSize(width: 900, height: 760)

        Window("Connect a Mac or Server", id: PairingWindow.id) {
            PairingWindowContent()
                .environment(model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

/// A session opened in a window of its own, with its panel.
private struct SessionWindow: View {
    let route: SessionRoute
    @State private var showsInspector = false

    var body: some View {
        NavigationStack {
            SessionPane(route: route, showsInspector: $showsInspector)
        }
    }
}

/// The pairing window, which closes once its "Open Sessions" is chosen.
private struct PairingWindowContent: View {
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        MacPairingView { dismissWindow(id: PairingWindow.id) }
    }
}
