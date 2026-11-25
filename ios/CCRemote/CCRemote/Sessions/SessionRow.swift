import CCRemoteCore
import SwiftUI

/// A session in the list: a mark when it needs you or runs, its title and when it last changed,
/// and under them one line more: what it waits for or does, or what was last asked of it.
struct SessionRow: View {
    let session: SessionInfo
    var attention: SessionAttention = .none
    /// In the "needs you" and "running" sections the folder isn't the section's, so the row names it.
    var showsFolder = false
    /// The spinner turns and the time ticks only where they can be seen.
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
        HStack(alignment: .top, spacing: 10) {
            indicator
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Highlight.text(session.displayTitle, query))
                        .font(.body.weight(attention == .none ? .regular : .medium))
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
                .padding(.top, 7)
                .accessibilityLabel("Сообщение не отправлено")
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
                .padding(.top, 7)
                .accessibilityLabel("Ждёт решения")
        case .running:
            Group {
                if animates {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "circle.dotted")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.inkSecondary)
                }
            }
            .padding(.top, 4)
            .accessibilityLabel("Claude работает")
        case .none:
            Color.clear.frame(width: 8, height: 8)
                .accessibilityHidden(true)
        }
    }

    // MARK: When

    @ViewBuilder
    private var trailing: some View {
        HStack(spacing: 4) {
            if isLive, session.desktop?.surface == "terminal" {
                Image(systemName: "apple.terminal")
                    .font(.system(size: 12))
                    .accessibilityLabel("Открыта в терминале на Mac")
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

    /// `2 мин`, `3 ч`, `вчера`, `5 дн`, `12 нояб.`.
    static func ago(_ date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "сейчас" }
        if seconds < 3600 { return "\(Int(seconds / 60)) мин" }
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) || seconds < 6 * 3600 { return "\(Int(seconds / 3600)) ч" }
        if calendar.isDateInYesterday(date) { return "вчера" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days < 7 { return "\(days) дн" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// `0:33`, `12:05`, `1:02:40`.
    private static func elapsed(since: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(since))
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    // MARK: The second line

    /// `Ждёт решения · cc-remote`, `Правит LocalStore.swift · на Mac`, or what was last asked.
    private var detail: Text? {
        let place: String? = isLive ? session.desktop.map { $0.surface == "terminal" ? "в терминале" : "на Mac" } : nil
        switch attention {
        case .waiting:
            let rest = [showsFolder ? session.folderName : nil, place].compactMap { $0 }
            return rest.reduce(Text("Ждёт решения").foregroundStyle(.waitingInk)) { Text("\($0) · \($1)") }
        case .running:
            let doing = activity?.tool ?? "Работает"
            let rest = [place ?? (showsFolder ? session.folderName : nil)].compactMap { $0 }
            return rest.reduce(Text(doing)) { Text("\($0) · \($1)") }
        case .none:
            if let unsent {
                let line = Text("Не отправлено").foregroundStyle(.dangerInk)
                return Text("\(line) · \(Self.oneLine(unsent))")
            }
            if ranWhenLost {
                return Text("Работала, когда пропала связь")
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
