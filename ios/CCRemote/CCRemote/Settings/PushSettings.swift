import CCRemoteCore
import SwiftUI

/// The settings' notifications: on or off, what iOS allows, and a test push from the Mac shown.
struct PushSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    private var push: PushNotifications { .shared }
    @State private var isTesting = false
    /// How the test went: sent, or why not.
    @State private var testResult: String?

    var body: some View {
        Section {
            Toggle("Когда сессия ждёт решения", isOn: Binding(get: { push.isOn && !isDenied }, set: turn))
            if push.isOn, !isDenied {
                Toggle("Когда Claude закончил", isOn: Binding(get: { push.isFinishedOn }, set: { push.setFinishedOn($0) }))
            }
            if isDenied {
                Button("Разрешить в Настройках iPhone") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
            } else if push.isOn {
                Button {
                    Task { await test() }
                } label: {
                    HStack {
                        Text("Прислать пробное")
                        Spacer()
                        if isTesting { ProgressView() }
                    }
                }
                .disabled(isTesting || model.remote == nil)
            }
            if let note = testResult ?? push.problem {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
        } header: {
            Text("Уведомления")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.inkSecondary)
                .textCase(nil)
        } footer: {
            Text(footer)
        }
        .task { await push.refresh() }
    }

    private var isDenied: Bool {
        push.authorization == .denied
    }

    private func turn(_ on: Bool) {
        testResult = nil
        Task {
            if on {
                if await !push.turnOn() { testResult = "iOS не разрешил уведомления" }
            } else {
                await push.turnOff()
            }
        }
    }

    private func test() async {
        guard let remote = model.remote else { return }
        isTesting = true
        defer { isTesting = false }
        do {
            try await remote.testPush()
            testResult = "Отправлено с «\(model.host?.name ?? "Mac")» — придёт через пару секунд."
        } catch {
            testResult = reason(error.localizedDescription)
        }
    }

    private var footer: String {
        guard let host = model.host, !host.isMac else {
            return "Приходят, когда на Mac пару минут никто не работает, а Claude просит разрешения, задаёт вопрос, ждёт утверждения плана или закончил. О конце сессий, начатых с телефона, — всегда: на Mac их не видно. Пока сессия открыта на телефоне, пушей о ней нет. Mac отправляет их через Apple своим ключом APNs."
        }
        return "Приходят, когда в терминалах \(host.word) пару минут никто не печатает, а Claude просит разрешения, задаёт вопрос, ждёт утверждения плана или закончил. О конце сессий, начатых с телефона, — всегда. Пока сессия открыта на телефоне, пушей о ней нет. \(host.word) отправляет их через Apple своим ключом APNs."
    }

    /// The Mac's or the server's reason, in the app's words where it is known.
    private func reason(_ message: String) -> String {
        let word = model.host?.word ?? "Mac"
        if message.contains("no APNs key") {
            let home = model.host?.isMac == false ? "~/.config/cc-remoted" : "~/Library/Application Support/cc-remoted"
            return "На \(word) нет ключа APNs: положите AuthKey_….p8 в \(home)."
        }
        if message.contains("push token") { return "\(word) ещё не получил адрес этого iPhone. Подождите пару секунд и попробуйте снова." }
        return "Не отправлено: \(message)"
    }
}
