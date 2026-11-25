import CCRemoteCore
import SwiftUI

/// Search over every session, over the whole screen: all of them until something is typed, then
/// the ones it is in, what was typed picked out: the title, the folder, the last message, the branch. A found
/// session opens on top, and swiping back returns to the results; the cross at the top closes the
/// search. The field is the app's own: the system one keeps a cross beside it.
struct SessionSearchScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var path: [SessionRoute] = []
    @FocusState private var isFocused: Bool

    private var query: String { text.trimmingCharacters(in: .whitespaces) }

    private var found: [SessionInfo] {
        let sessions = model.sessions.sorted { $0.updatedAtMs > $1.updatedAtMs }
        guard !query.isEmpty else { return sessions }
        return sessions.filter { session in
            Self.fields(of: session).contains { $0.localizedStandardContains(query) }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !query.isEmpty, !found.isEmpty {
                    Text("\(found.count) \(Russian.plural(found.count, "сессия", "сессии", "сессий"))")
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 6, trailing: 20))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                ForEach(found) { session in
                    // The keyboard goes first, then the session opens: UIKit gives the focus back on the
                    // way back to whatever had it when the session opened.
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                        if let hostId = model.currentHostId {
                            path.append(SessionRoute(session, hostId: hostId))
                        }
                    } label: {
                        SessionRow(session: session, attention: model.attention(for: session), showsFolder: true,
                                   isLive: model.connection == .connected, activity: model.activity(for: session), query: query)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20))
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .tint(.primary)
            .scrollDismissesKeyboard(.immediately)
            .overlay {
                if found.isEmpty, !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Поиск")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .navigationDestination(for: SessionRoute.self) { SessionView(route: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Поиск")
                        .font(.title2.bold())
                        .foregroundStyle(.ink)
                        .fixedSize()
                        .padding(.leading, 4)
                        .accessibilityAddTraits(.isHeader)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
            .safeAreaBar(edge: .bottom) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.inkSecondary)
                    TextField("Название, папка, ветка, текст", text: $text)
                        .focused($isFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .tint(.accent)
                    if !text.isEmpty {
                        Button("Стереть", systemImage: "xmark.circle.fill") { text = "" }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.inkSecondary)
                            .frame(minWidth: 36, minHeight: 36)
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
                .frame(height: 48)
                .glassEffect()
                .padding([.horizontal, .bottom], 16)
            }
        }
        // On the stack, not the list: the list's task would run again on the way back from a
        // session and bring the keyboard back.
        .task { isFocused = true }
    }

    /// What is searched, the title first.
    private static func fields(of session: SessionInfo) -> [String] {
        [session.displayTitle, session.lastPrompt, session.folderName, session.gitBranch, session.cwd.map(PathFormatting.short)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
    }
}
