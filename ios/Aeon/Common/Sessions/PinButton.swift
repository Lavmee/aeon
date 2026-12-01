import AeonCore
import SwiftUI

/// Pin or Unpin in a session's menu, as the sidebar of Claude's desktop app on the Mac has it;
/// nothing for a session that sidebar doesn't show. The Mac makes the change through a session open
/// in that app.
struct PinButton: View {
    @Environment(AppModel.self) private var model
    let session: SessionInfo

    var body: some View {
        if session.canPin {
            Group {
                // Shown under the pinned session it was started from, it isn't pinned itself.
                if session.isPinnedItself {
                    Button("Unpin", systemImage: "pin.slash") { Task { await model.setPinned(false, session) } }
                } else {
                    Button("Pin", systemImage: "pin") { Task { await model.setPinned(true, session) } }
                }
            }
            .disabled(model.connection != .connected)
        }
    }
}

/// A pin or an unpin the Mac couldn't do, and why.
struct PinFailure: Equatable {
    let pinned: Bool
    let message: String
}

extension View {
    /// Says why the Mac couldn't pin or unpin a session (`AppModel.pinFailure`).
    func pinFailureAlert() -> some View {
        modifier(PinFailureAlert())
    }
}

private struct PinFailureAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(model.pinFailure?.pinned == false ? "Couldn't Unpin" : "Couldn't Pin", isPresented: Binding(
            get: { model.pinFailure != nil },
            set: { if !$0 { model.pinFailure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.pinFailure?.message ?? "")
        }
    }
}
