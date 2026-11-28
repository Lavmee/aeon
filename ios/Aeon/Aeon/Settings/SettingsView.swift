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
                                Button(host.isMac ? "Показать сессии этого Mac" : "Показать сессии этого сервера", systemImage: "arrow.left.arrow.right") {
                                    model.select(hostId: host.id)
                                    dismiss()
                                }
                            }
                            Button(host.isMac ? "Отключить этот Mac" : "Отключить этот сервер", systemImage: "laptopcomputer.slash", role: .destructive) { forgetting = host }
                        } label: {
                            hostRow(host)
                        }
                        .swipeActions {
                            Button("Отключить", role: .destructive) { forgetting = host }
                        }
                    }
                    Button {
                        isAddingMac = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 34, height: 34)
                            Text("Подключить Mac или сервер")
                        }
                        .foregroundStyle(.accent)
                        .frame(minHeight: 36)
                    }
                } header: {
                    header(onlyMacs ? "Mac" : "Mac и серверы")
                } footer: {
                    Text(onlyMacs ? "Чтобы Mac тоже забыл этот iPhone, удалите его в меню Aeon на Mac." : "Чтобы Mac тоже забыл этот iPhone, удалите его в меню Aeon на Mac; на сервере — aeond revoke.")
                }
                PushSettingsSection()
                Section {
                    if model.hosts.count > 1 {
                        NavigationLink("Синхронизация Claude") { ClaudeSyncScreen() }
                    } else {
                        Text("Подключите второй Mac или сервер, чтобы переносить между ними память Claude, скиллы, моды и настройки.")
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                    }
                } header: {
                    header("Claude на компьютерах")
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
                        header("Лимиты подписки")
                    } footer: {
                        Text("Обновлено \(Self.observed(limits.observedAt)). Цифры приходят с запросами Claude на \(model.host?.word ?? "Mac").")
                    }
                }
                Section {
                    LabeledContent("Имя телефона", value: DeviceName.current)
                    LabeledContent("Ключ устройства", value: "В Keychain")
                    LabeledContent("ID") {
                        Text(String(model.phoneId.prefix(16)) + "…")
                            .font(.callout.monospaced())
                    }
                } header: {
                    header("Этот iPhone")
                } footer: {
                    Text("Ключ устройства не покидает телефон. Сессии и их история хранятся на телефоне, чтобы открываться сразу и читаться без связи.")
                }
                Section {
                    NavigationLink("Лицензии") { LicensesScreen() }
                } footer: {
                    Text("Aeon \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Настройки")
            .toolbar {
                Button(role: .close) { dismiss() }
            }
            .confirmationDialog("Отключить «\(forgetting?.name ?? "")»?", isPresented: isShown($forgetting), titleVisibility: .visible, presenting: forgetting) { host in
                Button("Отключить", role: .destructive) {
                    model.forget(hostId: host.id)
                    if model.hosts.isEmpty { dismiss() }
                }
            } message: { host in
                Text("Чтобы подключиться снова, понадобится новый QR-код. Сохранённые на телефоне сессии \(host.isMac ? "этого Mac" : "этого сервера") удалятся.")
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
                Text(isCurrent ? connectionText : "Не выбран")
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

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.inkSecondary)
            .textCase(nil)
    }

    private var connectionText: String {
        switch model.connection {
        case .idle: "Не подключён"
        case .connecting: "Подключение…"
        case .connected: "На связи"
        case .failed: "Нет связи"
        }
    }

    /// `в 16:05`, or `25 нояб. в 16:05`.
    private static func observed(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        return Calendar.current.isDateInToday(date) ? "в \(time)" : "\(date.formatted(.dateTime.day().month(.abbreviated))) в \(time)"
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
                Text(reset ? "сброшен" : "\(Int(window.usedPercent.rounded()))%")
                    .fontWeight(near ? .semibold : .regular)
                    .foregroundStyle(near ? (window.usedPercent >= 95 ? Color.dangerInk : Color.waitingInk) : Color.inkSecondary)
                    .monospacedDigit()
            }
            .font(.body)
            LimitBar(fraction: reset ? 0 : window.usedPercent / 100, color: LimitWindow.color(window.usedPercent))
            if let resetsAt = window.resetsAt, !reset {
                Text("Сброс \(Self.resetText(resetsAt))")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LimitWindow.spoken(Self.title(window.kind), window, now: .now))
    }

    private static func title(_ kind: String) -> String {
        switch kind {
        case "five_hour": "5 часов"
        case "seven_day": "Неделя"
        case "spend_limit": "Лимит расходов"
        default: kind
        }
    }

    /// `сегодня в 18:10`, `в пн, 30 ноября, в 14:00`.
    private static func resetText(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        if Calendar.current.isDateInToday(date) { return "сегодня в \(time)" }
        if Calendar.current.isDateInTomorrow(date) { return "завтра в \(time)" }
        return "в \(date.formatted(.dateTime.weekday(.abbreviated)).lowercased()), \(date.formatted(.dateTime.day().month(.wide))), в \(time)"
    }
}
