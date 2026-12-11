import AppKit
import SwiftUI

@main
struct AeonApp: App {
    // SwiftUI can invoke `App.init()` more than once at launch; keeping one shared instance avoids
    // starting a second `DaemonController` that leaks and spawns duplicate `aeond` processes.
    @MainActor private static let sharedController = DaemonController()

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let controller: DaemonController

    init() {
        let controller = Self.sharedController
        self.controller = controller
        AppDelegate.controller = controller
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPopoverView(controller: controller)
        } label: {
            if let helmet = controller.menuBarImage {
                Image(nsImage: helmet)
                    .accessibilityLabel("Aeon")
            } else {
                Image(systemName: controller.menuBarSymbol)
            }
        }
        .menuBarExtraStyle(.window)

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
