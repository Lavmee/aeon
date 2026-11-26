import AppKit
import SwiftUI

@main
struct CCRemoteApp: App {
    @State private var controller = DaemonController()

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

        Window("Подключить телефон", id: PairingView.windowID) {
            PairingView(controller: controller)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

extension DaemonController {
    /// The helmet in the menu bar: dimmed while the daemon is stopped, with a dot while a phone is
    /// connected. None when the daemon failed, which the warning sign says better, and when the
    /// app runs outside its bundle (`swift run`) without the picture.
    var menuBarImage: NSImage? {
        if case .failed = phase { return nil }
        let connected = status?.devices.contains(where: \.connected) == true && phase != .stopped
        return Self.helmet(dimmed: phase == .stopped, dot: connected)
    }

    /// The bundle's template, drawn over again: a template's alpha is what the menu bar paints, in
    /// black or white as the bar is.
    private static func helmet(dimmed: Bool, dot: Bool) -> NSImage? {
        guard let base = NSImage(named: "cc-remoteTemplate") else { return nil }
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
            if let status, status.devices.contains(where: \.connected) {
                return "iphone.radiowaves.left.and.right"
            }
            return "iphone"
        }
    }

    var statusLine: String {
        switch phase {
        case .starting: return "Запуск…"
        case .stopped: return "Остановлен"
        case .failed(let reason): return "Ошибка: \(reason)"
        case .external, .running:
            guard let status else { return phase == .external ? "Запущен вне приложения" : "Запуск…" }
            let reach = status.online ? "В сети" : "Только локальная сеть"
            let suffix = phase == .external ? " · вне приложения" : ""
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

        Divider()

        Button("Подключить телефон…") {
            Task {
                await controller.beginPairing()
                openWindow(id: PairingView.windowID)
                NSApp.activate()
            }
        }
        .disabled(controller.status == nil)

        devicesMenu
        if let running = controller.status?.running, !running.isEmpty {
            Menu("Сейчас работает (\(running.count))") {
                ForEach(running) { run in
                    Text("▶ \(URL(fileURLWithPath: run.cwd).lastPathComponent) — \(run.device)")
                }
            }
        }
        if let desktop = controller.status?.desktop, !desktop.isEmpty {
            // Sessions the phone reaches through the cc-remote mod, not a second Claude.
            let working = desktop.filter(\.busy).count
            Text("Сессий Claude на связи: \(desktop.count)" + (working > 0 ? ", работают: \(working)" : ""))
        }

        Divider()

        Menu("Claude: \(claudeLabel)") {
            Button("Выбрать файл…") { controller.chooseClaude() }
            Button("Искать автоматически") { controller.resetClaude() }
                .disabled(controller.claudeOverride == nil)
        }
        Toggle("Запускать при входе", isOn: Binding(
            get: { controller.launchAtLogin },
            set: { controller.setLaunchAtLogin($0) }
        ))
        Button("Открыть лог") { controller.revealLog() }
        if controller.phase == .stopped {
            Button("Запустить демон") { controller.start() }
        } else {
            Button("Перезапустить демон") { controller.restart() }
                .disabled(controller.phase == .external)
        }

        Divider()

        Button("Выйти") {
            controller.stop()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    @ViewBuilder
    private var devicesMenu: some View {
        let devices = controller.status?.devices ?? []
        Menu("Устройства (\(devices.count))") {
            if devices.isEmpty {
                Text("Нет подключённых устройств")
            }
            ForEach(devices) { device in
                Menu("\(device.connected ? "●" : "○") \(device.name)") {
                    Text(device.connected ? "Подключено сейчас" : "Не в сети")
                    Text("ID \(device.id.prefix(12))…")
                    Divider()
                    Button("Удалить устройство") {
                        Task { await controller.revoke(device) }
                    }
                }
            }
        }
    }

    private var claudeLabel: String {
        let path = controller.status?.claudeBin ?? controller.claudeOverride
        guard let path else { return "автопоиск" }
        if path.contains("/Claude/claude-code/") { return "из приложения Claude" }
        return path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}
