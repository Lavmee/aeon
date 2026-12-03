import AeonCore
import SwiftUI

/// A session in the list: a mark when it needs you, runs or stopped with an error, its title, its
/// agent's name where it isn't the Mac's first, and when it last changed, and under them one line
/// more: what it waits for or does, or what was last asked of it. In the drawer, the mark, the
/// title and the agent's name alone, on one line.
struct SessionRow: View {
    @Environment(AppModel.self) private var app
    let session: SessionInfo
    /// The drawer's: the mark says what the session waits for or does, the title which it is.
    var isCompact = false
    var attention: SessionAttention = .none
    /// In the "needs you" and "running" sections the folder isn't the section's, so the row names it.
    var showsFolder = false
    /// The dot breathes and the time ticks only where they can be seen.
    var animates = true
    /// The Mac answered: whether the session is open there is now, not as it was kept.
    var isLive = true
    /// What it is doing, while it runs.
    var activity: SessionActivity?
    /// What was searched for: shown in what it is found in.
    var query = ""
    /// The last message to it that didn't go.
    var unsent: String?
    /// It ran when the Mac was last heard from.
    var ranWhenLost = false

    var body: some View {
        if isCompact {
            HStack(spacing: 10) {
                indicator
                    .frame(width: 12)
                Text(session.displayTitle)
                    .font(.body.weight(isProminent ? .medium : .regular))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let agentTag {
                    AgentTag(name: agentTag)
                }
            }
            // The design's 22-point line, a little more than the font's own.
            .frame(minHeight: 22)
            .accessibilityElement(children: .combine)
        } else {
            fullRow
        }
    }

    /// The name of its agent, where it isn't the Mac's first.
    private var agentTag: String? {
        AgentCatalog.shared.tag(session.agent, hostId: app.currentHostId)
    }

    /// It needs you, works, stopped with an error or has a message that didn't go: its title
    /// stands out.
    private var isProminent: Bool {
        attention != .none || unsent != nil || failed
    }

    /// Its last turn ended in an error and nothing was said since. What it waits for or does now
    /// comes first, and so does a message of yours that didn't go.
    private var failed: Bool {
        session.lastError != nil && attention == .none && unsent == nil && !ranWhenLost
    }

    private var fullRow: some View {
        HStack(alignment: .top, spacing: 10) {
            indicator
                .frame(width: 12)
                .padding(.top, 7)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Highlight.text(session.displayTitle, query))
                        .font(.body.weight(isProminent ? .medium : .regular))
                        .foregroundStyle(.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    trailing
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                        .layoutPriority(1)
                }
                if let detail = detail {
                    detail
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    // MARK: The mark

    @ViewBuilder
    private var indicator: some View {
        if unsent != nil, attention == .none {
            Circle()
                .fill(.danger)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Message not sent")
        } else if failed {
            Circle()
                .fill(.danger)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Ended with an error")
        } else {
            mark
        }
    }

    @ViewBuilder
    private var mark: some View {
        switch attention {
        case .waiting:
            Circle()
                .fill(.waiting)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Needs you")
        case .running:
            WorkingDot(size: 8, column: 8, isActive: animates,
                       label: String(localized: "\(AgentCatalog.shared.name(session.agent, hostId: app.currentHostId)) is working"))
                .frame(height: 8)
        case .none:
            Color.clear.frame(width: 8, height: 8)
                .accessibilityHidden(true)
        }
    }

    // MARK: When

    @ViewBuilder
    private var trailing: some View {
        HStack(spacing: 4) {
            if let agentTag {
                AgentTag(name: agentTag)
            }
            if isLive, session.desktop?.surface == "terminal" {
                Image(systemName: "apple.terminal")
                    .font(.system(size: 12))
                    .accessibilityLabel("Open in Terminal")
            }
            if attention == .running, let since = activity?.since {
                // How long Claude has been at it, ticking each second where it can be seen.
                if animates {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.elapsed(since: since, now: context.date))
                    }
                    .monospacedDigit()
                } else {
                    Text(Self.elapsed(since: since, now: .now)).monospacedDigit()
                }
            } else {
                Text(Self.ago(session.updatedAt))
            }
        }
    }

    /// `2 min`, `3 h`, `yesterday`, `5 d`, `Nov 12`.
    static func ago(_ date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return String(localized: "now") }
        if seconds < 3600 { return String(localized: "\(Int(seconds / 60)) min") }
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) || seconds < 6 * 3600 { return String(localized: "\(Int(seconds / 3600)) h") }
        if calendar.isDateInYesterday(date) { return String(localized: "yesterday") }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days < 7 { return String(localized: "\(days) d") }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// `0:33`, `12:05`, `1:02:40`.
    private static func elapsed(since: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(since))
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    // MARK: The second line

    /// `Needs you · aeon`, `Editing LocalStore.swift · on Mac`, or what was last asked.
    private var detail: Text? {
        let place: String? = isLive ? session.desktop.map { $0.surface == "terminal" ? String(localized: "in Terminal") : String(localized: "on Mac") } : nil
        switch attention {
        case .waiting:
            let rest = [showsFolder ? session.folderName : nil, place].compactMap { $0 }
            return rest.reduce(Text("Needs you").foregroundStyle(.waitingInk)) { Text("\($0) · \($1)") }
        case .running:
            let doing = activity?.tool ?? String(localized: "Running")
            let rest = [place ?? (showsFolder ? session.folderName : nil)].compactMap { $0 }
            return rest.reduce(Text(doing)) { Text("\($0) · \($1)") }
        case .none:
            if let unsent {
                let line = Text("Not sent").foregroundStyle(.dangerInk)
                return Text("\(line) · \(Self.oneLine(unsent))")
            }
            if ranWhenLost {
                return Text("Was running when the connection was lost")
            }
            if failed {
                let rest = [showsFolder ? session.folderName : nil, place].compactMap { $0 }
                return rest.reduce(Text("Ended with an error").foregroundStyle(.dangerInk)) { Text("\($0) · \($1)") }
            }
            var parts: [String] = []
            if let prompt = session.lastPrompt, prompt != session.displayTitle {
                parts.append(Self.oneLine(prompt))
            } else if let branch = session.gitBranch, !branch.isEmpty, branch != "HEAD" {
                parts.append(branch)
            }
            if showsFolder { parts.insert(session.folderName, at: 0) }
            guard !parts.isEmpty else { return nil }
            return Text(Highlight.text(parts.joined(separator: " · "), query))
        }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    }
}

/// The name of a session's agent, quietly beside its title: a word, with no mark of the agent's
/// own.
private struct AgentTag: View {
    let name: String

    var body: some View {
        Text(verbatim: name)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.inkSecondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(.fillMuted))
    }
}

/// What was searched for, picked out where it is found: on the accent's soft tint, and bolder.
enum Highlight {
    static func text(_ string: String, _ query: String) -> AttributedString {
        var text = AttributedString(string)
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return text }
        var searchStart = string.startIndex
        while let range = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<string.endIndex) {
            if let start = AttributedString.Index(range.lowerBound, within: text),
               let end = AttributedString.Index(range.upperBound, within: text) {
                text[start..<end].backgroundColor = .accentSoft
                text[start..<end].inlinePresentationIntent = .stronglyEmphasized
            }
            searchStart = range.upperBound
        }
        return text
    }
}
