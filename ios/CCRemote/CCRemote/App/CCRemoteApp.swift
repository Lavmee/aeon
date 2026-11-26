import ForeskoChatSDK
import SwiftUI

@main
struct CCRemoteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                // The keyboard is up at once the first time a composer takes it.
                .task { ChatKeyboard.prewarm() }
        }
    }
}
