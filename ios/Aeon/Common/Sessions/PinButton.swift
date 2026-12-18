import AeonCore
import SwiftUI

/// Sidebar actions supported by this chat's agent.
struct PinButton: View {
    @Environment(AppModel.self) private var model
    let session: SessionInfo

    var body: some View {
        if session.canPin {
            Group {
                // Shown under the pinned session it was started from, it isn't pinned itself.
                if session.isPinnedItself {
                    Button("Unpin", systemImage: "pin.slash") { Task { await model.setPinned(false, session) } }
                    if session.canMovePin {
                        let pins = model.sessions.filter { $0.canMovePin }.sorted { ($0.pinned ?? .max) < ($1.pinned ?? .max) }
                        if let index = pins.firstIndex(where: { $0.id == session.id }) {
                            if let up = pins.pinPosition(from: index, to: index - 1) {
                                Button("Move Up", systemImage: "arrow.up") {
                                    Task { await model.setPinned(true, session, position: up) }
                                }
                            }
                            if let down = pins.pinPosition(from: index, to: index + 2) {
                                Button("Move Down", systemImage: "arrow.down") {
                                    Task { await model.setPinned(true, session, position: down) }
                                }
                            }
                        }
                    }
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
    let moved: Bool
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

    private var title: LocalizedStringKey {
        if model.pinFailure?.moved == true { return "Couldn't Move" }
        return model.pinFailure?.pinned == false ? "Couldn't Unpin" : "Couldn't Pin"
    }

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(
            get: { model.pinFailure != nil },
            set: { if !$0 { model.pinFailure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.pinFailure?.message ?? "")
        }
    }
}
