import AeonCore
import SwiftUI

/// ⌘K: sessions and messages with the words, over the window, which dims under it. The Mac
/// searches its transcripts as the words are typed; ↑ ↓ pick, ↩ opens, ⌘↩ opens in a window of
/// its own, esc closes. With a Mac too old to search, only the loaded list's names are looked at.
struct SearchPalette: View {
    /// Opens a session, at a found line if any.
    let open: (SessionRoute, UInt64?) -> Void
    let close: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var sessions: [SessionInfo] = []
    @State private var messages: [MessageHit] = []
    @State private var selected = 0
    @State private var isSearching = false
    @State private var isLocal = false
    @FocusState private var isFocused: Bool

    /// What a search starts over on.
    private struct SearchKey: Equatable {
        let query: String
        let host: String?
        let connected: Bool
    }

    /// What can be opened, in the order shown.
    private enum Hit: Hashable {
        case session(SessionInfo)
        case message(MessageHit)
    }

    private var hits: [Hit] {
        sessions.map(Hit.session) + messages.map(Hit.message)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.inkSecondary)
                TextField("Title, folder, branch, text", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .focused($isFocused)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                    .onKeyPress(.return, phases: .down) { press in
                        openSelected(inWindow: press.modifiers.contains(.command))
                        return .handled
                    }
                if isSearching {
                    ProgressView()
                        .controlSize(.small)
                }
                KeyCap(keys: "esc")
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            Divider()
            results
            Divider()
            HStack(spacing: 14) {
                legend("↑ ↓", "Select")
                legend("↩", "Open")
                legend("⌘↩", "Open in New Window")
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 34)
        }
        .frame(width: 640)
        .background(.macCard, in: .rect(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .onAppear { isFocused = true }
        // Again once the Mac answers: the words may come before it does.
        .task(id: SearchKey(query: query, host: app.currentHostId, connected: app.connection == .connected)) { await search() }
    }

    @ViewBuilder
    private var results: some View {
        let hits = hits
        if hits.isEmpty {
            Text(query.trimmingCharacters(in: .whitespaces).count < 2 ? "" : isSearching ? "" : String(localized: "Nothing found"))
                .foregroundStyle(.inkSecondary)
                .frame(maxWidth: .infinity, minHeight: 80)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !sessions.isEmpty {
                            header("Sessions")
                        }
                        ForEach(Array(hits.enumerated()), id: \.element) { index, hit in
                            if index == sessions.count, !messages.isEmpty {
                                header("Messages")
                            }
                            row(hit, isSelected: index == selected)
                                .id(index)
                                .onTapGesture { selected = index; openSelected(inWindow: false) }
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 420)
                .onChange(of: selected) { _, index in proxy.scrollTo(index) }
            }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.inkSecondary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    @ViewBuilder
    private func row(_ hit: Hit, isSelected: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            switch hit {
            case .session(let session):
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .foregroundStyle(.inkSecondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Highlight.text(session.displayTitle, query))
                        .lineLimit(1)
                    if let folder = session.cwd.map({ URL(fileURLWithPath: $0).lastPathComponent }) {
                        Text(verbatim: [folder, session.gitBranch].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 11))
                            .foregroundStyle(.inkSecondary)
                    }
                }
                Spacer(minLength: 0)
                if app.decisions.contains(where: { $0.sessionId == session.id }) {
                    Text("Needs You")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.waitingInk)
                }
            case .message(let hit):
                Image(systemName: hit.isClaude ? "sparkle" : "person")
                    .foregroundStyle(.inkSecondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(highlighted(hit))
                        .lineLimit(2)
                    Text(verbatim: title(of: hit.sessionId))
                        .font(.system(size: 11))
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isSelected ? Color.macSelection : .clear, in: .rect(cornerRadius: 8))
        .contentShape(.rect)
    }

    private func legend(_ keys: String, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            KeyCap(keys: keys)
            Text(title)
        }
        .font(.system(size: 11))
        .foregroundStyle(.inkSecondary)
    }

    /// The snippet with the words in bold, where the Mac says they are.
    private func highlighted(_ hit: MessageHit) -> AttributedString {
        var text = AttributedString(hit.snippet)
        for range in hit.highlighted {
            guard let lower = AttributedString.Index(range.lowerBound, within: text),
                  let upper = AttributedString.Index(range.upperBound, within: text) else { continue }
            text[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            text[lower..<upper].foregroundColor = .ink
        }
        return text
    }

    private func title(of sessionId: String) -> String {
        sessions.first { $0.id == sessionId }?.displayTitle
            ?? app.sessions.first { $0.id == sessionId }?.displayTitle ?? sessionId
    }

    private func move(_ step: Int) {
        guard !hits.isEmpty else { return }
        selected = min(max(selected + step, 0), hits.count - 1)
    }

    private func openSelected(inWindow: Bool) {
        let hits = hits
        guard hits.indices.contains(selected), let hostId = app.currentHostId else { return }
        let (sessionId, line): (String, UInt64?) = switch hits[selected] {
        case .session(let session): (session.id, nil)
        case .message(let hit): (hit.sessionId, hit.line)
        }
        let route = SessionRoute(hostId: hostId, sessionId: sessionId, title: title(of: sessionId))
        if inWindow {
            openWindow(value: route)
        } else {
            open(route, line)
        }
        close()
    }

    /// Asks the Mac a moment after the last keystroke; what it finds comes a session at a time.
    private func search() async {
        let words = query.trimmingCharacters(in: .whitespaces)
        guard words.count >= 2 else {
            sessions = []
            messages = []
            return
        }
        try? await Task.sleep(for: .milliseconds(220))
        guard !Task.isCancelled, let remote = app.remote else { return }
        if isLocal {
            filterLocally(words)
            return
        }
        isSearching = true
        defer { isSearching = false }
        var found: [SessionInfo] = []
        var said: [MessageHit] = []
        do {
            for try await event in remote.search(words) {
                guard case .hits(let session, let hits) = event else { continue }
                found.append(session)
                said += hits
                sessions = found
                messages = said
                selected = min(selected, max(0, found.count + said.count - 1))
            }
            if found.isEmpty {
                sessions = []
                messages = []
            }
        } catch let error as RemoteError where error.isOutdated {
            isLocal = true
            filterLocally(words)
        } catch {}
    }

    /// The loaded list's names, for a Mac too old to search.
    private func filterLocally(_ words: String) {
        sessions = app.sessions.filter { session in
            [session.displayTitle, session.lastPrompt, session.cwd, session.gitBranch]
                .compactMap { $0 }
                .contains { $0.localizedStandardContains(words) }
        }
        messages = []
        selected = 0
    }
}
