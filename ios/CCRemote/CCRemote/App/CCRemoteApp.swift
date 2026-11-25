import ForeskoChatSDK
import SwiftUI

@main
struct CCRemoteApp: App {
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
