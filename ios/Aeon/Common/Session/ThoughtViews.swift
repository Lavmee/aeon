import SwiftUI

/// Claude thinking without words to show, on a row of its own as the desktop app shows it:
/// `Thought for 9s`.
struct ThoughtRow: View {
    let thought: Thought

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "lightbulb")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 16)
            Text(thought.title)
        }
        .font(.subheadline)
        .foregroundStyle(.inkSecondary)
        .frame(minHeight: 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(thought.spokenTitle)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A thought without words among the steps of an opened group: the line, small.
struct ThoughtStep: View {
    let thought: Thought

    var body: some View {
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
    }
}

/// A thought whose words the transcript recorded, rendered as Markdown with an optional toggle
/// between its on-device translation and original text.
struct ThoughtTextView: View {
    @Environment(SessionModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var toggleTick = 0
    let id: String
    let thought: ThoughtText

    private var isShowingTranslation: Bool {
        thought.translation != nil && !thought.showsOriginal
    }

    private var transitionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3)
    }

    private var textTransition: AnyTransition {
        reduceMotion ? .opacity : AnyTransition(BlurReplaceTransition.blurReplace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                MarkdownBlocks(markdown: thought.displayed)
                    .id(isShowingTranslation)
                    .transition(textTransition)
            }
            if thought.translation != nil {
                HStack(spacing: 4) {
                    Image(systemName: "translate")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.inkSecondary)
                        .symbolEffect(.bounce, value: reduceMotion ? 0 : toggleTick)
                        .accessibilityHidden(true)
                    (thought.showsOriginal ? Text("Original") : Text("Translated"))
                        .foregroundStyle(.inkSecondary)
                        .contentTransition(.opacity)
                    Text("·")
                        .foregroundStyle(.inkSecondary)
                        .accessibilityHidden(true)
                    Button {
                        toggleTick += 1
                        withAnimation(transitionAnimation) {
                            model.toggleThoughtOriginal(messageID: id)
                        }
                    } label: {
                        (thought.showsOriginal ? Text("Show Translation") : Text("Show Original"))
                            .contentTransition(.opacity)
                    }
                    .fontWeight(.medium)
                    .foregroundStyle(.accent)
                    .buttonStyle(.plain)
                    .frame(minHeight: 28)
                    .contentShape(.rect)
                }
                .font(.footnote)
                .transition(.opacity)
            }
        }
        .animation(transitionAnimation, value: isShowingTranslation)
        .animation(transitionAnimation, value: thought.translation != nil)
        .sensoryFeedback(.selection, trigger: toggleTick)
        #if os(iOS)
        .frame(maxWidth: 560, alignment: .leading)
        #endif
        .frame(maxWidth: .infinity, alignment: .leading)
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
                    ThinkingNowRow(since: status.since, excerpt: status.excerpt,
                                   translatedExcerpt: status.translatedExcerpt,
                                   showsOriginal: status.showsOriginalExcerpt, now: context.date)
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
    let translatedExcerpt: String?
    let showsOriginal: Bool
    let now: Date
    @Environment(SessionModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var toggleTick = 0

    private var displayedExcerpt: String? {
        !showsOriginal ? (translatedExcerpt ?? excerpt) : excerpt
    }

    private var transitionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.28)
    }

    private var textTransition: AnyTransition {
        reduceMotion ? .opacity : AnyTransition(BlurReplaceTransition.blurReplace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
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
                if let displayedExcerpt {
                    ZStack(alignment: .topLeading) {
                        Text(displayedExcerpt)
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                            .lineLimit(2)
                            .id(displayedExcerpt)
                            .transition(textTransition)
                    }
                    .padding(.leading, 23)
                }
            }
            .accessibilityElement(children: .combine)
            if translatedExcerpt != nil, excerpt != nil {
                Button {
                    toggleTick += 1
                    withAnimation(transitionAnimation) {
                        model.toggleLiveThoughtOriginal()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "translate")
                            .font(.system(size: 11, weight: .medium))
                            .symbolEffect(.bounce, value: reduceMotion ? 0 : toggleTick)
                            .accessibilityHidden(true)
                        (showsOriginal ? Text("Show Translation") : Text("Show Original"))
                            .contentTransition(.opacity)
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.accent)
                    .frame(minHeight: 24)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.leading, 23)
                .transition(.opacity)
            }
        }
        .animation(transitionAnimation, value: displayedExcerpt)
        .animation(transitionAnimation, value: showsOriginal)
        .animation(transitionAnimation, value: translatedExcerpt != nil)
        .sensoryFeedback(.selection, trigger: toggleTick)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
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
