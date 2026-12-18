import SwiftUI

/// The menu bar's commands and their keys, as the design's keyboard list has them.
struct AeonCommands: Commands {
    let app: AppModel
    @FocusedValue(\.pane) private var pane
    @FocusedValue(\.showsInspector) private var showsInspector
    @FocusedValue(\.isSearching) private var isSearching
    @FocusedValue(\.sessionModel) private var model

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Session") { pane?.wrappedValue = .new(folder: nil) }
                .keyboardShortcut("n")
                .disabled(pane == nil)
        }
        CommandMenu("Session") {
            Button("Search") { isSearching?.wrappedValue = true }
                .keyboardShortcut("k")
                .disabled(isSearching == nil)
            Button("Previous Session") { step(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(pane == nil)
            Button("Next Session") { step(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(pane == nil)
            Divider()
            Button("Compact View") { model?.setDetailed(false) }
                .keyboardShortcut("1")
                .disabled(model == nil)
            Button("Detailed View") { model?.setDetailed(true) }
                .keyboardShortcut("2")
                .disabled(model == nil)
            Button("Session Panel") { withAnimation(.smooth(duration: 0.35)) { showsInspector?.wrappedValue.toggle() } }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(showsInspector == nil)
            Button("Changes") { withAnimation(.smooth(duration: 0.35)) { model?.showsChanges.toggle() } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(model == nil)
            Divider()
            Button("Stop") { model?.interrupt() }
                .keyboardShortcut(".")
                .disabled(model.map { $0.codexQueueOnly || ($0.phase == .idle && $0.desktop?.busy != true) } ?? true)
        }
    }

    /// Opens the session above or below the open one in the sidebar; with none open, the first or
    /// the last. It stops at the ends.
    private func step(_ delta: Int) {
        guard let pane, let hostId = app.currentHostId else { return }
        let order = SidebarSections(app, agent: app.shownAgent).order
        guard !order.isEmpty else { return }
        let current = pane.wrappedValue?.route.flatMap { route in order.firstIndex { $0.id == route.sessionId } }
        let next = current.map { min(max($0 + delta, 0), order.count - 1) } ?? (delta > 0 ? 0 : order.count - 1)
        pane.wrappedValue = .session(SessionRoute(order[next], hostId: hostId))
    }
}

extension FocusedValues {
    /// The session of the window in front.
    @Entry var sessionModel: SessionModel?
}
