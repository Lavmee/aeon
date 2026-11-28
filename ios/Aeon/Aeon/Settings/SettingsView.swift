import AeonCore
import SwiftUI

/// The app's settings, as iOS shows its own: the Macs this iPhone is paired with, notifications,
/// the subscription's limits, this iPhone, the licenses and the version.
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
                PushSettingsSection()
                Section {
                    if model.hosts.count > 1 {
                        NavigationLink("Claude Sync") { ClaudeSyncScreen() }
                    } else {
                        Text("Connect a second Mac or server to carry Claude's memory, skills, mods and settings between them.")
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                    }
                } header: {
                    header("Claude on Your Computers")
                }
                if let limits = model.limits {
                    Section {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(limits.windows, id: \.kind) { window in
                                LimitDetail(window: window)
                            }
                        }
                        .padding(.vertical, 6)
                    } header: {
                        header("Subscription Limits")
                    } footer: {
                        Text("Updated \(Self.observed(limits.observedAt)). The figures come with Claude's requests on \(model.host?.word ?? "Mac").")
                    }
                }
                Section {
                    LabeledContent("Phone Name", value: DeviceName.current)
                    LabeledContent("Device Key", value: String(localized: "In the Keychain"))
                    LabeledContent("ID") {
                        Text(String(model.phoneId.prefix(16)) + "…")
                            .font(.callout.monospaced())
                    }
                } header: {
                    header("This iPhone")
                } footer: {
                    Text("The device key never leaves the phone. Sessions and their history are kept on the phone, so they open at once and can be read offline.")
                }
                Section {
                    NavigationLink("Licenses") { LicensesScreen() }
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

    /// `at 4:05 PM`, or `Nov 25 at 4:05 PM`.
    private static func observed(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        return Calendar.current.isDateInToday(date) ? String(localized: "at \(time)") : String(localized: "\(date.formatted(.dateTime.day().month(.abbreviated))) at \(time)")
    }

    private func isShown(_ host: Binding<PairedHost?>) -> Binding<Bool> {
        Binding { host.wrappedValue != nil } set: { if !$0 { host.wrappedValue = nil } }
    }
}

/// One window of the limits: its name and how much is used, a bar, and when it starts over.
private struct LimitDetail: View {
    let window: LimitWindow

    var body: some View {
        let reset = window.hasReset()
        let near = window.usedPercent >= 80 && !reset
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.title(window.kind))
                Spacer()
                Text(reset ? "reset" : "\(Int(window.usedPercent.rounded()))%")
                    .fontWeight(near ? .semibold : .regular)
                    .foregroundStyle(near ? (window.usedPercent >= 95 ? Color.dangerInk : Color.waitingInk) : Color.inkSecondary)
                    .monospacedDigit()
            }
            .font(.body)
            LimitBar(fraction: reset ? 0 : window.usedPercent / 100, color: LimitWindow.color(window.usedPercent))
            if let resetsAt = window.resetsAt, !reset {
                Text("Resets \(Self.resetText(resetsAt))")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LimitWindow.spoken(Self.title(window.kind), window, now: .now))
    }

    private static func title(_ kind: String) -> String {
        switch kind {
        case "five_hour": String(localized: "5 Hours")
        case "seven_day": String(localized: "Week")
        case "spend_limit": String(localized: "Spend Limit")
        default: kind
        }
    }

    /// `today at 6:10 PM`, `on Mon, November 30, at 2:00 PM`.
    private static func resetText(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        if Calendar.current.isDateInToday(date) { return String(localized: "today at \(time)") }
        if Calendar.current.isDateInTomorrow(date) { return String(localized: "tomorrow at \(time)") }
        // Mid-sentence, the weekday is written as the language writes it there: capitalized in
        // English, lowercase in Russian.
        let day = date.formatted(Date.FormatStyle(capitalizationContext: .middleOfSentence).weekday(.abbreviated).day().month(.wide))
        return String(localized: "on \(day), at \(time)")
    }
}
