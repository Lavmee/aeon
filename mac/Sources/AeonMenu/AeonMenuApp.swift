import AppKit
import SwiftUI

@main
struct AeonApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var controller = DaemonController()

    init() {
        AppDelegate.controller = controller
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(controller: controller)
        } label: {
            if let helmet = controller.menuBarImage {
                Image(nsImage: helmet)
                    .accessibilityLabel("Aeon")
            } else {
                Image(systemName: controller.menuBarSymbol)
            }
        }

        Window("Pair a Phone", id: PairingView.windowID) {
            PairingView(controller: controller)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

/// Takes the Aeon app's request to pair with this Mac (`LocalPairing`), from the app's launch on.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var controller: DaemonController?
    @MainActor private var pairing: LocalPairing?

    @MainActor
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let controller = Self.controller else { return }
        let pairing = LocalPairing(controller: controller)
        pairing.listen()
        self.pairing = pairing
    }
}

extension DaemonController {
    /// The helmet in the menu bar: dimmed while the daemon is stopped, with a dot while a phone is
    /// connected. None when the daemon failed, which the warning sign says better, and when the
    /// app runs outside its bundle (`swift run`) without the picture.
    var menuBarImage: NSImage? {
        if case .failed = phase { return nil }
        // The Aeon app on this Mac is connected whenever it runs: the dot is for the others.
        let connected = status?.devices.contains { $0.connected && !$0.isThisMac } == true && phase != .stopped
        return Self.helmet(dimmed: phase == .stopped, dot: connected)
    }

    /// The bundle's template, drawn over again: a template's alpha is what the menu bar paints, in
    /// black or white as the bar is.
    private static func helmet(dimmed: Bool, dot: Bool) -> NSImage? {
        guard let base = NSImage(named: "aeonTemplate") else { return nil }
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: dimmed ? 0.4 : 1)
            if dot {
                // In the corner under the wing, with a gap cut around it so that it reads apart
                // from the helmet's chin.
                let spot = NSRect(x: rect.maxX - 4, y: rect.minY, width: 4, height: 4)
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: spot.insetBy(dx: -1, dy: -1)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                NSBezierPath(ovalIn: spot).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Without the picture: what the daemon does, as a symbol.
    var menuBarSymbol: String {
        switch phase {
        case .failed: return "exclamationmark.triangle"
        case .stopped: return "iphone.slash"
        default:
            if let status, status.devices.contains(where: { $0.connected && !$0.isThisMac }) {
                return "iphone.radiowaves.left.and.right"
            }
            return "iphone"
        }
    }

    var statusLine: String {
        switch phase {
        case .starting: return String(localized: "Starting…")
        case .stopped: return String(localized: "Stopped")
        case .failed(let reason): return String(localized: "Error: \(reason)")
        case .external, .running:
            guard let status else { return phase == .external ? String(localized: "Running outside the app") : String(localized: "Starting…") }
            let reach = status.online ? String(localized: "Online") : String(localized: "Local network only")
            let suffix = phase == .external ? String(localized: " · outside the app") : ""
            return "\(reach) · \(status.hostName)\(suffix)"
        }
    }
}

struct MenuContent: View {
    let controller: DaemonController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(controller.statusLine)
        if let error = controller.actionError {
            Text("⚠︎ \(error)")
        }
        if let installing = controller.status?.update?.installing {
            Text("Updating to \(installing)…")
        } else if let latest = controller.status?.update?.latest {
            Button("Update to \(latest)") {
                Task { await controller.installUpdate() }
            }
        }

        Divider()

        Button("Pair a Phone…") {
            Task {
                await controller.beginPairing()
                openWindow(id: PairingView.windowID)
                NSApp.activate()
            }
        }
        .disabled(controller.status == nil)

        devicesMenu
        if let running = controller.status?.running, !running.isEmpty {
            Menu("Running Now (\(running.count))") {
                ForEach(running) { run in
                    Text("▶ \(URL(fileURLWithPath: run.cwd).lastPathComponent) — \(run.device)")
                }
            }
        }
        if let desktop = controller.status?.desktop, !desktop.isEmpty {
            // Sessions the phone reaches through the aeon mod, not a second Claude.
            let working = desktop.filter(\.busy).count
            if working > 0 {
                Text("Claude sessions reached: \(desktop.count), working: \(working)")
            } else {
                Text("Claude sessions reached: \(desktop.count)")
            }
        }

        Divider()

        Menu("Claude: \(claudeLabel)") {
            Button("Choose File…") { controller.chooseClaude() }
            Button("Find Automatically") { controller.resetClaude() }
                .disabled(controller.claudeOverride == nil)
        }
        agentsMenu
        harnessItems
        antigravityItems
        Toggle("Open at Login", isOn: Binding(
            get: { controller.launchAtLogin },
            set: { controller.setLaunchAtLogin($0) }
        ))
        updatesMenu
        Button("Open Log") { controller.revealLog() }
        if controller.phase == .stopped {
            Button("Start Daemon") { controller.start() }
        } else {
            Button("Restart Daemon") { controller.restart() }
                .disabled(controller.phase == .external)
        }

        Divider()

        Button("Quit") {
            controller.stop()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    @ViewBuilder
    private var agentsMenu: some View {
        Menu("Agents") {
            agentToggle("claude", title: "Claude Code")
            agentToggle("antigravity", title: "Antigravity")
            agentToggle("dsh", title: "DeepSeek Harness")
        }
    }

    private func agentToggle(_ id: String, title: String) -> some View {
        Toggle(isOn: Binding(
            get: { controller.isAgentEnabled(id) },
            set: { on in Task { await controller.setAgent(id, enabled: on) } }
        )) {
            Text(verbatim: title)
        }
    }

    @ViewBuilder
    private var devicesMenu: some View {
        let devices = controller.status?.devices ?? []
        Menu("Devices (\(devices.count))") {
            if devices.isEmpty {
                Text("No paired devices")
            }
            ForEach(devices) { device in
                let dot = device.connected ? "●" : "○"
                Menu {
                    Text(device.connected ? "Connected now" : "Offline")
                    Text("ID \(device.id.prefix(12))…")
                    Divider()
                    Button("Remove Device") {
                        Task { await controller.revoke(device) }
                    }
                } label: {
                    // The Aeon app on this Mac, which shows its sessions here without a QR code.
                    if device.isThisMac {
                        Text("\(dot) \(device.name) — this Mac")
                    } else {
                        Text("\(dot) \(device.name)")
                    }
                }
            }
        }
    }

    /// Aeon's plugin in DeepSeek Harness, while DSH lacks it or has an older one.
    @ViewBuilder
    private var harnessItems: some View {
        let harness = controller.harness
        if harness.installing {
            Text("Adding Aeon to DeepSeek Harness…")
        } else {
            switch harness.state {
            case .missing:
                Button("Add Aeon to DeepSeek Harness") { harness.install() }
            case .outdated:
                Button("Update Aeon in DeepSeek Harness") { harness.install() }
            case .unopened:
                Text("Open DeepSeek Harness once to add Aeon to it")
            case .absent, .current:
                EmptyView()
            }
        }
        if let error = harness.error {
            Text("⚠︎ \(error)")
        }
    }

    /// Aeon's plugin in Antigravity, while Antigravity lacks it or has an older one.
    @ViewBuilder
    private var antigravityItems: some View {
        let antigravity = controller.antigravity
        if antigravity.installing {
            Text("Adding Aeon to Antigravity…")
        } else {
            switch antigravity.state {
            case .missing:
                Button("Add Aeon to Antigravity") { antigravity.install() }
            case .outdated:
                Button("Update Aeon in Antigravity") { antigravity.install() }
            case .absent, .current:
                EmptyView()
            }
        }
        if let error = antigravity.error {
            Text("⚠︎ \(error)")
        }
    }

    @ViewBuilder
    private var updatesMenu: some View {
        let update = controller.status?.update
        Menu("Updates") {
            if let version = controller.status?.version {
                Text("Version \(version)")
            }
            if update?.installing == nil, update?.latest == nil {
                Button("Check for Updates") {
                    Task { await controller.checkForUpdates() }
                }
                if controller.upToDate {
                    Text("Up to date")
                }
            }
            if let failed = update?.failed, update?.installing == nil {
                Text("The update to \(failed) didn’t go through")
                Button("Open Update Log") { controller.revealUpdateLog() }
            }
            Divider()
            Toggle("Update Automatically", isOn: Binding(
                get: { controller.updatesAutomatically },
                set: { on in Task { await controller.setUpdatesAutomatically(on) } }
            ))
        }
        // An older daemon has no updates to tell of.
        .disabled(update == nil)
    }

    private var claudeLabel: String {
        let path = (controller.status?.claudeBin).flatMap { $0.isEmpty ? nil : $0 } ?? controller.claudeOverride
        guard let path else { return String(localized: "automatic") }
        if path.contains("/Claude/claude-code/") { return String(localized: "from the Claude app") }
        return path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}
