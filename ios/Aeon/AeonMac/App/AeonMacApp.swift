import AppKit
import SwiftUI

@main
struct AeonMacApp: App {
    @NSApplicationDelegateAdaptor(MacApp.self) private var delegate
    @State private var model: AppModel
    @AppStorage(MacPreferences.showsMenuBarIcon) private var showsMenuBarIcon = true

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        MacApp.model = model
    }

    var body: some Scene {
        Window(Text(verbatim: "Aeon"), id: "main") {
            MainWindow()
                .environment(model)
                .frame(minWidth: 760, minHeight: 480)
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
                // A Mac's connections don't live through its sleep: start them over on waking.
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    Task { await model.resume() }
                }
        }
        .defaultSize(width: 1280, height: 800)
        .commands { AeonCommands(app: model) }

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

        Settings {
            MacSettingsView()
                .environment(model)
        }

        MenuBarExtra(isInserted: $showsMenuBarIcon) {
            MenuBarPanel()
                .environment(model)
        } label: {
            // The sessions that wait, as the panel lists them: one row each.
            MenuBarLabel(waiting: Set(model.decisions.map(\.sessionId)).count)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The app's mark in the menu bar, with how many sessions wait for a decision.
private struct MenuBarLabel: View {
    let waiting: Int

    var body: some View {
        if waiting > 0 {
            Label("\(waiting)", systemImage: "exclamationmark.bubble.fill")
                .labelStyle(.titleAndIcon)
        } else {
            Image(systemName: "bubble.left.and.text.bubble.right")
        }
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
