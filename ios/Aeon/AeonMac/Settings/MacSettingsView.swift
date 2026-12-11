import AeonCore
import ServiceManagement
import SwiftUI

/// Aeon › Settings: the app, the computers it is paired with, its notifications, where Claude's
/// decisions go, the subscription's limits, and how the shown computer updates itself.
struct MacSettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Computers", systemImage: "desktopcomputer") { ComputerSettings() }
            Tab("Notifications", systemImage: "bell") { NotificationSettings() }
            Tab("Where to Answer", systemImage: "questionmark.bubble") {
                Form { DecisionRouteSection() }
                    .formStyle(.grouped)
            }
            Tab("Limits", systemImage: "gauge.with.dots.needle.33percent") {
                NavigationStack { LimitsScreen() }
            }
            Tab("Updates", systemImage: "arrow.down.circle") {
                Form { UpdateSection() }
                    .formStyle(.grouped)
            }
        }
        .frame(width: 580, height: 440)
    }
}

/// Whether the app opens at login and stays in the menu bar, how the chat shows Claude's steps, and
/// the mode new sessions start in.
private struct GeneralSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(MacPreferences.showsMenuBarIcon) private var showsMenuBarIcon = true
    @AppStorage(SessionModel.detailedKey) private var isDetailed = false
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var mode = AgentMode.lastPicked
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Open at Login", isOn: Binding(get: { opensAtLogin }, set: setOpensAtLogin))
                Toggle(isOn: $showsMenuBarIcon) {
                    Text("Menu Bar Icon")
                    Text("Decisions and the sessions' state without a window open")
                }
                if let loginError {
                    Text(loginError)
                        .foregroundStyle(.errorInk)
                }
            }
            Section {
                Picker("Chat View", selection: $isDetailed) {
                    Text("Compact View").tag(false)
                    Text("Detailed View").tag(true)
                }
                // The modes of the shown Mac's first agent, which new sessions are of.
                if let agent = AgentCatalog.shared.agent(nil, hostId: app.currentHostId), !agent.offeredModes.isEmpty {
                    Picker("Permission Mode", selection: Binding(get: { AgentMode.starting(from: mode, of: agent) }, set: {
                        mode = $0
                        AgentMode.lastPicked = $0
                    })) {
                        ForEach(agent.offeredModes) { option in
                            Text(agent.name(of: option)).tag(Optional(option.id))
                        }
                    }
                }
            } footer: {
                Text("The model and the mode can be changed in each session, in the composer.")
            }
            ThoughtTranslationSection()
        }
        .formStyle(.grouped)
    }

    private func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// The Macs and servers the app is paired with, connecting another, and how they know this Mac.
private struct ComputerSettings: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var forgetting: PairedHost?
    @State private var name = DeviceName.current

    var body: some View {
        Form {
            Section {
                ForEach(app.hosts) { host in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.name)
                            Text(state(of: host))
                                .font(.system(size: 11))
                                .foregroundStyle(.inkSecondary)
                        }
                        Spacer()
                        if host.id != app.currentHostId {
                            Button("Show") { app.select(hostId: host.id) }
                        }
                        Button("Disconnect") { forgetting = host }
                    }
                }
                Button("Connect a Mac or Server") { openWindow(id: PairingWindow.id) }
            }
            Section {
                LabeledContent("Device Key") {
                    Text(verbatim: String(app.phoneId.prefix(16)) + "…")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                }
                TextField("Name for Computers", text: $name)
                    .onSubmit { DeviceName.current = name }
                    .onChange(of: name) { _, value in DeviceName.current = value }
            } footer: {
                Text("Computers know this Mac by its key, kept in the Keychain; the name is what their device lists show.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(forgetting.map { String(localized: "Disconnect “\($0.name)”?") } ?? "", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), presenting: forgetting) { host in
            Button("Disconnect", role: .destructive) { app.forget(hostId: host.id) }
        } message: { host in
            host.isMac
                ? Text("To connect again, you'll need a new QR code. This Mac's sessions saved on the phone will be deleted.")
                : Text("To connect again, you'll need a new QR code. This server's sessions saved on the phone will be deleted.")
        }
    }

    private func state(of host: PairedHost) -> String {
        let kind = host.isThisMac == true ? String(localized: "This Mac") : host.isMac ? "Mac" : (host.os ?? "")
        guard host.id == app.currentHostId else { return kind }
        let now: String = switch app.connection {
        case .connected: String(localized: "connected")
        case .failed: String(localized: "offline")
        default: String(localized: "connecting")
        }
        return "\(kind) · \(now)"
    }
}

/// Which notifications come: a decision with its buttons, a finished session, one stopped by an
/// error.
private struct NotificationSettings: View {
    @AppStorage(Notifier.Setting.decisions) private var decisions = true
    @AppStorage(Notifier.Setting.finished) private var finished = true
    @AppStorage(Notifier.Setting.errors) private var errors = true

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $decisions) {
                    Text("When a Session Needs You")
                    Text("Allow and Deny right in the notification")
                }
                Toggle("When Claude Finishes", isOn: $finished)
                Toggle("When a Session Stops with an Error", isOn: $errors)
            } footer: {
                Text("Notifications come while Aeon runs, in the menu bar too, and while its window isn't in front.")
            }
        }
        .formStyle(.grouped)
    }
}

/// The Mac app's own settings, by name.
enum MacPreferences {
    static let showsMenuBarIcon = "showsMenuBarIcon"
}
