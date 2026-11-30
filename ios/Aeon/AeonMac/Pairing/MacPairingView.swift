import AeonCore
import AppKit
import SwiftUI

/// Connecting a computer: this Mac, through Aeon in its menu bar, with no code; another Mac or a
/// server by the link its Aeon menu or `aeond pair` gives, pasted or as its QR code through the
/// camera. While it connects, and once it has.
struct MacPairingView: View {
    /// Called with "Open Sessions" once connected: the window that asked closes then.
    var onDone: (() -> Void)?
    @Environment(AppModel.self) private var app
    @State private var link = ""
    @State private var connecting: String?
    @State private var connected: String?
    @State private var errorMessage: String?
    @State private var isScanning = false
    /// The hosts before connecting: the new one is the one not among them.
    @State private var before: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            if let connected {
                done(connected)
            } else if let connecting {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Connecting to \(connecting)…")
                        .font(.title3.weight(.semibold))
                    Text("Exchanging keys. It takes a moment.")
                        .foregroundStyle(.inkSecondary)
                }
                .frame(maxHeight: .infinity)
            } else {
                choices
            }
        }
        .padding(32)
        .frame(width: 560)
        .frame(minHeight: 440)
        .onChange(of: app.hosts.map(\.id)) { _, ids in
            guard connecting != nil, let new = app.hosts.first(where: { !before.contains($0.id) }) ?? app.hosts.first(where: { ids.contains($0.id) && $0.id == app.currentHostId }) else { return }
            connected = new.name
            connecting = nil
        }
        .sheet(isPresented: $isScanning) {
            QRCameraSheet { code in
                link = code
                useLink()
            }
        }
        .onChange(of: app.pairingError) { _, error in
            guard let error, connecting != nil else { return }
            errorMessage = error
            app.pairingError = nil
            connecting = nil
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect a Mac or Server")
                    .font(.title.bold())
                Text("Aeon drives Claude Code sessions on the computer they run on. The connection is direct and encrypted.")
                    .foregroundStyle(.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if ThisMac.canPair, !app.hosts.contains(where: { $0.isThisMac == true }) {
                card {
                    HStack(alignment: .top, spacing: 14) {
                        icon("desktopcomputer")
                        VStack(alignment: .leading, spacing: 4) {
                            Text("This Mac")
                                .font(.headline)
                            Text("\(ThisMac.name) · found automatically")
                                .font(.subheadline)
                                .foregroundStyle(.inkSecondary)
                            Text("Aeon is already in the menu bar: this Mac's Claude Code sessions need no code.")
                                .font(.subheadline)
                                .foregroundStyle(.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 2)
                            Button("Use This Mac") { useThisMac() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                                .padding(.top, 8)
                        }
                    }
                }
            }
            card {
                HStack(alignment: .top, spacing: 14) {
                    icon("link")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Another Mac or Server")
                            .font(.headline)
                        Text("With its pairing link")
                            .font(.subheadline)
                            .foregroundStyle(.inkSecondary)
                        Text("On a Mac: Aeon in the menu bar → “Pair a Phone…”. On a server: aeond pair.")
                            .font(.subheadline)
                            .foregroundStyle(.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                        HStack {
                            TextField(text: $link) { Text(verbatim: "aeon://pair?…") }
                                .textFieldStyle(.roundedBorder)
                                .typedAsIs()
                                .onSubmit(useLink)
                            Button("Connect", action: useLink)
                                .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .padding(.top, 8)
                        // The other computer's QR code, when its link can't be copied over.
                        Button {
                            isScanning = true
                        } label: {
                            Label("Scan QR Code…", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(.link)
                        .padding(.top, 4)
                    }
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.errorInk)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.dangerSoft, in: .rect(cornerRadius: 10))
            }
        }
    }

    private func done(_ name: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.success)
            Text("\(name) is connected")
                .font(.title2.bold())
            Text("Its sessions are in the sidebar now. You can add computers in Settings.")
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
            HStack {
                Button("Connect Another") {
                    connected = nil
                    link = ""
                }
                Button("Open Sessions") { onDone?() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.top, 12)
        }
        .frame(maxHeight: .infinity)
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.surface, in: .rect(cornerRadius: 14, style: .continuous))
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.accent)
            .frame(width: 36, height: 36)
            .background(.accentSoft, in: .rect(cornerRadius: 9))
    }

    private func useThisMac() {
        errorMessage = nil
        before = Set(app.hosts.map(\.id))
        connecting = ThisMac.name
        if let error = ThisMac.ask(app) {
            errorMessage = error
            connecting = nil
        }
    }

    private func useLink() {
        errorMessage = nil
        guard let parsed = PairingLink(link) else {
            errorMessage = String(localized: "That's not a pairing link. It starts with aeon://pair.")
            return
        }
        before = Set(app.hosts.map(\.id))
        connecting = parsed.hostName ?? String(localized: "New Mac")
        Task {
            do {
                try await app.pair(parsed, deviceName: DeviceName.current)
                connected = app.host?.name ?? parsed.hostName
                connecting = nil
            } catch {
                errorMessage = error.localizedDescription
                connecting = nil
            }
        }
    }
}

/// The Mac the app runs on, paired through Aeon in its menu bar: it can't read the daemon's
/// files from the sandbox, so it asks that app, which hands back a pairing link for it alone.
enum ThisMac {
    /// Aeon for the menu bar, which runs the daemon here.
    static let hostBundleId = "tech.annexflow.aeon.mac"

    static var name: String { Host.current().localizedName ?? "Mac" }

    /// Aeon for the menu bar: the copy that runs, which runs the daemon. Asking another copy
    /// (a build beside the installed app) would start it as a second app in the menu bar.
    static var hostApp: URL? {
        NSRunningApplication.runningApplications(withBundleIdentifier: hostBundleId).first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: hostBundleId)
    }

    /// Aeon for the menu bar is on this Mac.
    static var canPair: Bool { hostApp != nil }

    /// Asks Aeon in the menu bar for a pairing link; the link comes back as a URL the app opens,
    /// and pairs without asking, as its nonce is the app's own. What went wrong, if anything.
    @MainActor
    static func ask(_ app: AppModel) -> String? {
        guard let host = hostApp else {
            return String(localized: "Aeon for the menu bar isn't on this Mac.")
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let nonce = bytes.map { String(format: "%02x", $0) }.joined()
        app.thisMacNonce = nonce
        var components = URLComponents()
        components.scheme = "aeon-host"
        components.host = "pair"
        components.queryItems = [URLQueryItem(name: "nonce", value: nonce), URLQueryItem(name: "name", value: DeviceName.current)]
        guard let url = components.url else { return nil }
        NSWorkspace.shared.open([url], withApplicationAt: host, configuration: NSWorkspace.OpenConfiguration())
        return nil
    }
}

/// The window "Connect a Mac or Server" opens.
enum PairingWindow {
    static let id = "pairing"
}
