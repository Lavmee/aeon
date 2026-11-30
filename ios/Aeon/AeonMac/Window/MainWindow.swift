import AeonCore
import SwiftUI

/// The main window: the sidebar of sessions, and the open one or a new one; with no Mac yet, how
/// to connect one.
struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var pane: Pane?
    @SceneStorage("inspector") private var showsInspector = true
    @State private var isSearching = false
    /// The sidebar is there from the window's first frame: left to itself, the split view opens
    /// with it hidden and slides it in.
    @State private var columns = NavigationSplitViewVisibility.all
    /// A line a search found, for the session it opens to show.
    @State private var focusLine: UInt64?

    var body: some View {
        Group {
            if app.hosts.isEmpty {
                MacPairingView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.macWindow)
            } else {
                NavigationSplitView(columnVisibility: $columns) {
                    Sidebar(pane: $pane) { isSearching = true }
                        .navigationSplitViewColumnWidth(min: 220, ideal: MacMetrics.sidebar, max: 340)
                } detail: {
                    detail
                }
            }
        }
        .overlay {
            if isSearching {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.18)
                        .ignoresSafeArea()
                        .onTapGesture { isSearching = false }
                    SearchPalette { route, line in
                        pane = .session(route)
                        focusLine = line
                    } close: {
                        isSearching = false
                    }
                    .padding(.top, 90)
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
        }
        .animation(.smooth(duration: 0.2), value: isSearching)
        // A session of a Mac no longer shown is no longer the window's.
        .onChange(of: app.currentHostId) {
            if let route = pane?.route, route.hostId != app.currentHostId { pane = nil }
        }
        // A notification, the menu bar or a link asked for a session.
        .onChange(of: app.opening, initial: true) { _, route in
            guard let route else { return }
            pane = .session(route)
            app.opening = nil
        }
        .focusedSceneValue(\.pane, $pane)
        // A notification or the menu bar brings this window back, once closed too.
        .onAppear { MacApp.openMainWindow = { openWindow(id: "main") } }
        .focusedSceneValue(\.showsInspector, $showsInspector)
        .focusedSceneValue(\.isSearching, $isSearching)
    }

    @ViewBuilder
    private var detail: some View {
        switch pane {
        case .session(let route):
            SessionPane(route: route, showsInspector: $showsInspector, focusLine: $focusLine)
        case .new(let folder):
            NewSessionScreen(initialFolder: folder) { pane = .session($0) }
                .id(folder)
                .background(.macWindow)
        case nil:
            EmptyPane { pane = .new(folder: nil) }
        }
    }
}

/// Nothing open: the first session to start, or a session to pick.
private struct EmptyPane: View {
    let start: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let name = app.host?.name ?? "Mac"
        Group {
            if app.sessions.isEmpty, app.connection == .connected {
                ContentUnavailableView {
                    Label("Start a Session", systemImage: "square.and.pencil")
                } description: {
                    Text("Pick a folder on \(name) and write a task. Claude Code starts there, and its decisions come here.")
                } actions: {
                    Button("New Session", action: start)
                        .buttonStyle(.borderedProminent)
                }
            } else if app.sessions.isEmpty, app.connection == .connecting {
                ProgressView("Connecting to \(name)…")
            } else {
                ContentUnavailableView("Pick a session in the sidebar or start a new one.", systemImage: "bubble.left.and.text.bubble.right")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.macWindow)
    }
}

extension FocusedValues {
    /// The main window's open pane, for the menu's commands.
    @Entry var pane: Binding<Pane?>?
    /// Whether the main window shows the session's panel.
    @Entry var showsInspector: Binding<Bool>?
    /// Whether the main window shows its search.
    @Entry var isSearching: Binding<Bool>?
}
