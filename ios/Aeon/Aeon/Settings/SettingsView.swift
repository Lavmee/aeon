import AeonCore
import SwiftUI

/// The app's settings, as iOS shows its own: the Macs this iPhone is paired with first, then a row
/// for each of the rest, which opens a screen of its own, and the version.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: PairedHost?
    @State private var isAddingMac = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(model.hosts) { host in
                        Menu {
                            if host.id != model.currentHostId {
                                Button(host.isMac ? "Show This Mac's Sessions" : "Show This Server's Sessions", systemImage: "arrow.left.arrow.right") {
                                    model.select(hostId: host.id)
                                    dismiss()
                                }
                            }
                            Button(host.isMac ? "Disconnect This Mac" : "Disconnect This Server", systemImage: "laptopcomputer.slash", role: .destructive) { forgetting = host }
                        } label: {
                            hostRow(host)
                        }
                        .swipeActions {
                            Button("Disconnect", role: .destructive) { forgetting = host }
                        }
                    }
                    Button {
                        isAddingMac = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 34, height: 34)
                            Text("Connect a Mac or Server")
                        }
                        .foregroundStyle(.accent)
                        .frame(minHeight: 36)
                    }
                } header: {
                    header(onlyMacs ? "Macs" : "Macs and Servers")
                } footer: {
                    Text(onlyMacs ? "To make the Mac forget this iPhone too, remove it in the Aeon menu on the Mac." : "To make the Mac forget this iPhone too, remove it in the Aeon menu on the Mac; on a server, run aeond revoke.")
                }
                Section {
                    NavigationLink { PushSettingsScreen() } label: { row("Notifications", systemImage: "bell") }
                    if model.host != nil {
                        NavigationLink {
                            Form { DecisionRouteSection() }
                                .navigationTitle("Where to Answer")
                        } label: {
                            row("Where to Answer", systemImage: "questionmark.bubble")
                        }
                        NavigationLink {
                            Form { UpdateSection() }
                                .navigationTitle("Updates")
                        } label: {
                            row("Updates", systemImage: "arrow.down.circle")
                        }
                    }
                    if let limits = model.limits {
                        NavigationLink { LimitsScreen() } label: {
                            row("Subscription Limits", systemImage: "gauge.with.dots.needle.33percent", value: Self.used(limits))
                        }
                    }
                    NavigationLink {
                        if model.hosts.count > 1 {
                            ClaudeSyncScreen()
                        } else {
                            Form {
                                Text("Connect a second Mac or server to carry Claude's memory, skills, mods and settings between them.")
                                    .foregroundStyle(.inkSecondary)
                            }
                            .navigationTitle("Claude Sync")
                        }
                    } label: {
                        row("Claude Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    NavigationLink {
                        Form { ThoughtTranslationSection() }
                            .navigationTitle("Translate Thoughts")
                    } label: {
                        row("Translate Thoughts", systemImage: "translate",
                            value: ThoughtTranslation.shared.isEnabled ? String(localized: "On") : nil)
                    }
                }
                Section {
                    NavigationLink { ThisPhoneScreen() } label: { row("This iPhone", systemImage: "iphone") }
                    NavigationLink { LicensesScreen() } label: { row("Licenses", systemImage: "doc.text") }
                } footer: {
                    Text("Aeon \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                Button(role: .close) { dismiss() }
            }
            .confirmationDialog("Disconnect “\(forgetting?.name ?? "")”?", isPresented: isShown($forgetting), titleVisibility: .visible, presenting: forgetting) { host in
                Button("Disconnect", role: .destructive) {
                    model.forget(hostId: host.id)
                    if model.hosts.isEmpty { dismiss() }
                }
            } message: { host in
                Text(host.isMac
                     ? "To connect again, you'll need a new QR code. This Mac's sessions saved on the phone will be deleted."
                     : "To connect again, you'll need a new QR code. This server's sessions saved on the phone will be deleted.")
            }
            .sheet(isPresented: $isAddingMac) {
                NavigationStack {
                    PairingView { isAddingMac = false }
                        .toolbar {
                            Button(role: .close) { isAddingMac = false }
                        }
                }
            }
        }
    }

    /// Only Macs are paired: the section speaks of nothing else.
    private var onlyMacs: Bool { model.hosts.allSatisfy(\.isMac) }

    /// A Mac or a server: a tile, green while it is the one on the line, its name and how it stands.
    private func hostRow(_ host: PairedHost) -> some View {
        let isCurrent = host.id == model.currentHostId
        let isOnline = isCurrent && model.connection == .connected
        return HStack(spacing: 12) {
            Image(systemName: host.isMac ? "laptopcomputer" : "server.rack")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isOnline ? Color.success : Color.inkSecondary)
                .frame(width: 34, height: 34)
                .background(isOnline ? Color.successSoft : Color.fillMuted, in: .rect(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name)
                    .font(.body)
                    .foregroundStyle(.ink)
                Text(isCurrent ? connectionText : String(localized: "Not selected"))
                    .font(.footnote)
                    .foregroundStyle(isOnline ? Color.successInk : Color.inkSecondary)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.inkFaint)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// A row that opens a screen of its own: its symbol on a tile, as the Macs have, its name, and
    /// what it stands at.
    private func row(_ title: LocalizedStringKey, systemImage: String, value: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.inkSecondary)
                .frame(width: 34, height: 34)
                .background(Color.fillMuted, in: .rect(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(.ink)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .foregroundStyle(.inkSecondary)
                    .monospacedDigit()
            }
        }
        .frame(minHeight: 36)
    }

    /// How much of the five-hour window is used, `34%`, or of the first window the account has.
    private static func used(_ limits: AccountLimits) -> String? {
        guard let window = limits.session ?? limits.windows.first else { return nil }
        let fraction = window.hasReset() ? 0 : window.usedPercent / 100
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.inkSecondary)
            .textCase(nil)
    }

    private var connectionText: String {
        switch model.connection {
        case .idle: String(localized: "Disconnected")
        case .connecting: String(localized: "Connecting…")
        case .connected: String(localized: "Connected")
        case .failed: String(localized: "No connection")
        }
    }

    private func isShown(_ host: Binding<PairedHost?>) -> Binding<Bool> {
        Binding { host.wrappedValue != nil } set: { if !$0 { host.wrappedValue = nil } }
    }
}

/// This iPhone as the Macs know it: its name, its key, and the id they pair it by.
private struct ThisPhoneScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                LabeledContent("Phone Name", value: DeviceName.current)
                LabeledContent("Device Key", value: String(localized: "In the Keychain"))
                LabeledContent("ID") {
                    Text(String(model.phoneId.prefix(16)) + "…")
                        .font(.callout.monospaced())
                }
            } footer: {
                Text("The device key never leaves the phone. Sessions and their history are kept on the phone, so they open at once and can be read offline.")
            }
        }
        .navigationTitle("This iPhone")
    }
}
