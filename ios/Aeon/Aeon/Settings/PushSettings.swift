import AeonCore
import SwiftUI

/// The notifications' screen in the settings: on or off, what iOS allows, and a test push from the
/// Mac shown.
struct PushSettingsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    private var push: PushNotifications { .shared }
    @State private var isTesting = false
    /// How the test went: sent, or why not.
    @State private var testResult: String?

    var body: some View {
        Form {
            Section {
                Toggle("When a Session Needs You", isOn: Binding(get: { push.isOn && !isDenied }, set: turn))
                if push.isOn, !isDenied {
                    Toggle("When Claude Finishes", isOn: Binding(get: { push.isFinishedOn }, set: { push.setFinishedOn($0) }))
                }
                if isDenied {
                    Button("Allow in iPhone Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                } else if push.isOn {
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("Send a Test")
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
            } footer: {
                Text(footer)
            }
        }
        .navigationTitle("Notifications")
        .task { await push.refresh() }
    }

    private var isDenied: Bool {
        push.authorization == .denied
    }

    private func turn(_ on: Bool) {
        testResult = nil
        Task {
            if on {
                if await !push.turnOn() { testResult = String(localized: "iOS didn't allow notifications") }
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
            testResult = String(localized: "Sent from “\(model.host?.name ?? "Mac")” — it will arrive in a couple of seconds.")
        } catch {
            let message = error.localizedDescription
            // The relay no longer takes the handle the Mac had (revoked, or its key changed): the
            // Macs get new ones at once, rather than the next day.
            if PushNotifications.relay != nil, message.contains("is gone") {
                await push.renew()
                testResult = String(localized: "The notification address was renewed — try again.")
            } else {
                testResult = reason(message)
            }
        }
    }

    private var footer: String {
        guard let host = model.host, !host.isMac else {
            return String(localized: "They come when nobody has used the Mac for a couple of minutes and Claude asks for permission, asks a question, waits for a plan's approval, or finishes. When a session started from the phone ends, they always come: the Mac doesn't show it. While a session is open on the phone, there are no pushes about it. \(delivery("Mac"))")
        }
        return String(localized: "They come when nobody has typed in the terminals on \(host.word) for a couple of minutes and Claude asks for permission, asks a question, waits for a plan's approval, or finishes. When a session started from the phone ends, they always come. While a session is open on the phone, there are no pushes about it. \(delivery(host.word))")
    }

    /// How the pushes get here: through the push relay, sealed for this phone, or straight from the
    /// machine with its own key.
    private func delivery(_ machine: String) -> String {
        if PushNotifications.relay != nil {
            return String(localized: "\(machine) sends them through Aeon's notification server and encrypts the text for this iPhone: the server can't see it.")
        }
        return String(localized: "\(machine) sends them through Apple with its own APNs key.")
    }

    /// The Mac's or the server's reason, in the app's words where it is known.
    private func reason(_ message: String) -> String {
        let word = model.host?.word ?? "Mac"
        if message.contains("no APNs key") {
            let home = model.host?.isMac == false ? "~/.config/aeond" : "~/Library/Application Support/aeond"
            return String(localized: "There's no APNs key on \(word): put AuthKey_….p8 in \(home).")
        }
        if message.contains("push token") { return String(localized: "\(word) hasn't received this iPhone's address yet. Wait a couple of seconds and try again.") }
        if message.contains("reaching the push relay") { return String(localized: "\(word) couldn't reach the notification server.") }
        if message.contains("push relay answered 429") { return String(localized: "Too many notifications in a row — try again in a minute.") }
        return String(localized: "Not sent: \(message)")
    }
}
