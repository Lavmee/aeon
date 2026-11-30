import AppKit
import Foundation
import Security

/// Pairs the Aeon app on this Mac with the daemon, without a QR code. The app is sandboxed and
/// can't read the daemon's home, so it asks here, by opening `aeon-host://pair?nonce=…&name=…`
/// in this app. A pairing link is made as for a phone and given back with the app's nonce, opened
/// in that very app, found by its bundle id and checked by its signature: a link opened by its
/// scheme would go to whatever app claims `aeon://`.
@MainActor
final class LocalPairing: NSObject {
    private let controller: DaemonController
    /// One request at a time, and not more often than this: a page can open the URL too.
    private var lastAsked: Date?

    init(controller: DaemonController) {
        self.controller = controller
    }

    /// Listens for the URL: a menu bar app has no window to take it.
    func listen() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handle(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let components = URLComponents(string: text),
              components.scheme == "aeon-host", components.host == "pair",
              let nonce = components.queryItems?.first(where: { $0.name == "nonce" })?.value,
              nonce.count >= 16, nonce.count <= 128
        else { return }
        if let lastAsked, Date().timeIntervalSince(lastAsked) < 3 { return }
        lastAsked = Date()
        Task { await pair(nonce: nonce) }
    }

    private func pair(nonce: String) async {
        guard let client = Self.clientApp() else { return }
        if !Self.isGenuine(client) {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = String(localized: "Connect this Aeon app to the Mac?")
            alert.informativeText = String(localized: "\(client.path) asks to see and drive Claude Code on this Mac. Its signature isn’t the one Aeon expects: connect it only if you built it yourself.")
            alert.addButton(withTitle: String(localized: "Connect"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        guard let link = await controller.localPairingLink(),
              var components = URLComponents(string: link)
        else { return }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "nonce", value: nonce)]
        guard let url = components.url else { return }
        do {
            try await NSWorkspace.shared.open([url], withApplicationAt: client, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            controller.report(error)
        }
    }

    /// The Mac app: the copy that runs, which just asked; or the one Launch Services knows.
    private static func clientApp() -> URL? {
        let id = Bundle.main.object(forInfoDictionaryKey: "AeonClientBundleId") as? String ?? "tech.annexflow.aeon"
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
    }

    /// Whether the app is signed as the Mac app of the team this app was built for
    /// (`AeonClientTeam`, which `build-app.sh` writes from the iOS project's signing).
    private static func isGenuine(_ app: URL) -> Bool {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let id = info["AeonClientBundleId"] as? String, let team = info["AeonClientTeam"] as? String,
              !id.isEmpty, !team.isEmpty
        else { return false }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let text = "identifier \"\(id)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }
}
