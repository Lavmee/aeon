import SwiftUI

/// What Claude thought, on a row of its own as the desktop app shows it: `Thought for 9s ›`, its
/// words under it on a tap, as steps open. A thought Claude kept to itself is the line alone.
struct ThoughtRow: View {
    @Environment(SessionModel.self) private var model
    let messageID: String
    let thought: Thought

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if thought.hasWords {
                Button {
                    withAnimation(.smooth(duration: 0.3)) { model.toggleThought(messageID: messageID, thoughtID: thought.id) }
                } label: {
                    title(chevron: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(thought.spokenTitle)
                .accessibilityValue(thought.isOpen ? "expanded" : "collapsed")
                if thought.isOpen {
                    ThoughtWords(text: thought.text, size: 15, lineSpacing: 3)
                        .padding(.leading, 16)
                        .padding(.vertical, 2)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Color.surfaceRaised)
                                .frame(width: 2)
                        }
                        .padding(.leading, 7)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            } else {
                title(chevron: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(thought.spokenTitle)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func title(chevron: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lightbulb")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(thought.title)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.inkFaint)
                    .rotationEffect(.degrees(thought.isOpen ? 90 : 0))
                    .accessibilityHidden(true)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.inkSecondary)
        .frame(minHeight: 32)
        .contentShape(.rect)
    }
}

/// A thought among the steps of an opened group: the line, small, and its words under it.
struct ThoughtStep: View {
    let thought: Thought

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(thought.title)
            } icon: {
                Image(systemName: "lightbulb")
                    .font(.system(size: 11, weight: .medium))
            }
            .labelStyle(StepLabelStyle())
            .font(.footnote)
            .foregroundStyle(.inkSecondary)
            .accessibilityLabel(thought.spokenTitle)
            if thought.hasWords {
                ThoughtWords(text: thought.text, size: 13, lineSpacing: 2)
                    .padding(.leading, 22)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Icon and title 8 points apart, the icon in a 14-point column: the steps' rhythm.
private struct StepLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .frame(width: 14)
            configuration.title
        }
    }
}

/// Claude's words in a thought, a paragraph each, with the Markdown it writes inline.
private struct ThoughtWords: View {
    let text: String
    let size: CGFloat
    let lineSpacing: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                Text(Self.inline(paragraph))
                    .font(.system(size: size))
                    .lineSpacing(lineSpacing)
                    .foregroundStyle(.inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }
        }
        .textSelection(.enabled)
    }

    private var paragraphs: [String] {
        text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// `**words**` and `code` as Markdown says, the line breaks kept.
    private static func inline(_ paragraph: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: paragraph, options: options)) ?? AttributedString(paragraph)
    }
}

/// What Claude does now, as the chat's last row, as the step under way is shown: thinking, with
/// its time, or writing, or starting, or compacting the conversation; or the phone getting back to
/// the Mac.
struct LiveStatusView: View {
    let status: LiveStatus

    var body: some View {
        Group {
            switch status.kind {
            case .thinking:
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    ThinkingNowRow(since: status.since, excerpt: status.excerpt, now: context.date)
                }
            case .writing:
                working(String(localized: "Writing…"))
            case .starting(let agent):
                working(String(localized: "Starting \(agent)…"))
            case .compacting:
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    CompactingNowRow(since: status.since, now: context.date)
                }
            case .reconnecting(let host):
                working(String(localized: "Reconnecting to \(host)…"))
            case .macWaiting(let host):
                HStack(spacing: 8) {
                    Circle()
                        .fill(.waiting)
                        .frame(width: 8, height: 8)
                        .frame(width: 15)
                    Text("Waiting for you on \(host)")
                        .foregroundStyle(.inkSecondary)
                }
                .font(.subheadline.weight(.medium))
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            WorkingDot()
            Text(text)
                .shimmering()
        }
        .font(.subheadline.weight(.medium))
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

/// Claude thinking now: the bulb breathing, `Thinking… 0:07`, and under it the latest of its
/// words, when the Mac streams them, changing every few seconds.
struct ThinkingNowRow: View {
    let since: Date?
    let excerpt: String?
    let now: Date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                // The symbol's own effect: an endless animation begun on appearing would carry the
                // row's own moves along with it.
                Image(systemName: "lightbulb")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.inkSecondary)
                    .symbolEffect(.pulse.wholeSymbol, options: .repeat(.continuous), isActive: !reduceMotion)
                    .frame(width: 15)
                    .accessibilityHidden(true)
                Text("Thinking…")
                    .fontWeight(.medium)
                    .shimmering()
                if let elapsed {
                    Text(elapsed)
                        .foregroundStyle(.inkSecondary)
                        .monospacedDigit()
                }
            }
            .font(.subheadline)
            if let excerpt {
                Text(excerpt)
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(2)
                    .padding(.leading, 23)
                    .id(excerpt)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: excerpt)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// `0:07`, as the line over the field counts.
    private var elapsed: String? {
        since.map { since in
            let seconds = max(0, now.timeIntervalSince(since))
            return Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
        }
    }
}

/// Claude Code compacting the conversation, as Claude on the Mac shows it: the dot, `Compacting the
/// conversation 0:51`, and under it how long that takes.
struct CompactingNowRow: View {
    let since: Date?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                WorkingDot()
                Text("Compacting the conversation")
                    .fontWeight(.medium)
                    .shimmering()
                if let since {
                    Text(Duration.seconds(max(0, now.timeIntervalSince(since))).formatted(.time(pattern: .minuteSecond)))
                        .foregroundStyle(.inkSecondary)
                        .monospacedDigit()
                }
            }
            .font(.subheadline)
            // Under the words, past the dot's column.
            Text("Usually 1–2 minutes")
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
                .padding(.leading, 23)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
