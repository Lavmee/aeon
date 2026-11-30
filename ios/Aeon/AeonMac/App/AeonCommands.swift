import SwiftUI

/// The menu bar's commands and their keys, as the design's keyboard list has them.
struct AeonCommands: Commands {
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
            Divider()
            Button("Compact View") { model?.setDetailed(false) }
                .keyboardShortcut("1")
                .disabled(model == nil)
            Button("Detailed View") { model?.setDetailed(true) }
                .keyboardShortcut("2")
                .disabled(model == nil)
            Button("Session Panel") { showsInspector?.wrappedValue.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(showsInspector == nil)
            Button("Changes") { model?.showsChanges.toggle() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(model == nil)
            Divider()
            Button("Stop") { model?.interrupt() }
                .keyboardShortcut(".")
                .disabled(model.map { $0.phase == .idle && $0.desktop?.busy != true } ?? true)
        }
    }
}

extension FocusedValues {
    /// The session of the window in front.
    @Entry var sessionModel: SessionModel?
}
