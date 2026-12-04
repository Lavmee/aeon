import SwiftUI

/// The open session beside its chat, as the desktop app's right pane: how full Claude's context
/// is, its task list, the files its edits changed, and what it left running, commands and agents.
/// Under the chat on the right, out with a swipe to the left or the button in the chat's bar.
struct SessionPanel: View {
    let model: SessionModel
    /// The panel is out, not only laid out under the chat: its bar grows as it comes.
    let isShown: Bool
    /// Puts the chat back and opens the changes screen over it.
    let showChanges: () -> Void

    var body: some View {
        let files = FileChanges.group(model.edits)
        let running = model.background.filter { $0.state == .running }
        let ended = model.background.filter { $0.state != .running }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                WhoAndWhere(model: model)
                ContextSection(model: model, fill: model.context, isShown: isShown)
                if !model.plan.isEmpty {
                    section("Tasks", trailing: Text(progress).foregroundStyle(.inkSecondary)) {
                        PlanList(plan: model.plan)
                    }
                }
                if !files.isEmpty {
                    section("Changes", trailing: DiffLabel.text(model.diffTotal).fontWeight(.semibold)) {
                        FileRows(files: files, open: showChanges)
                    }
                }
                if !running.isEmpty {
                    section("In Progress") {
                        TaskRows(tasks: running)
                    }
                }
                if !ended.isEmpty {
                    section("Finished") {
                        TaskRows(tasks: Array(ended.suffix(Self.endedShown).reversed()))
                    }
                }
                // Under the cards that are always there, where the others would come.
                if model.plan.isEmpty, files.isEmpty, model.background.isEmpty {
                    EmptyPanel(agentName: model.agentName)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 28)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .navigationTitle("Session")
        .inlineLargeToolbarTitle()
    }

    /// How many ended tasks the panel keeps in view, the latest first.
    private static let endedShown = 8

    /// `3 of 5`, of the task list.
    private var progress: String {
        let done = model.plan.filter { $0.status == .done }.count
        return String(localized: "\(done) of \(model.plan.count)")
    }

    private func section<Content: View>(_ title: LocalizedStringKey, trailing: Text? = nil, @ViewBuilder content: () -> Content) -> some View {
        PanelSection(title: title, trailing: trailing, content: content)
    }
}

/// Whose session it is and where it runs: the agent, the computer, the folder (an agent's
/// workspace) and its branch. The chat's title names only the computer and the folder, so the
/// branch is here.
private struct WhoAndWhere: View {
    let model: SessionModel

    var body: some View {
        let card = VStack(spacing: 0) {
            row("Agent") {
                AgentTag(agent: model.agent, name: AgentCatalog.shared.product(model.agent, hostId: model.hostId), size: Self.tagSize)
            }
            Divider().overlay(Color.line)
            row("Computer") { value(model.hostName) }
            if let place = model.folderAndBranch {
                Divider().overlay(Color.line)
                row(model.agentInfo?.workspaces == true ? "Workspace" : "Folder") { value(place) }
            }
        }
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
        #if os(macOS)
        // The Mac's inspector heads each section, this one too.
        PanelSection(title: "Who and Where") { card }
        #else
        // The iPhone's panel opens with the card alone, as the session's own header.
        card
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Who and Where")
        #endif
    }

    private func row<Value: View>(_ key: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        HStack(spacing: 12) {
            Text(key)
                .foregroundStyle(.inkSecondary)
            Spacer(minLength: 0)
            value()
        }
        .font(Self.font)
        .padding(.horizontal, Self.inset)
        .frame(minHeight: Self.rowHeight)
        .accessibilityElement(children: .combine)
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text)
            .foregroundStyle(.ink)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    #if os(macOS)
    private static let tagSize = AgentTag.Size.regular
    private static let font = Font.system(size: 12)
    private static let rowHeight: CGFloat = 30
    private static let inset: CGFloat = 12
    #else
    private static let tagSize = AgentTag.Size.large
    private static let font = Font.subheadline
    private static let rowHeight: CGFloat = 44
    private static let inset: CGFloat = 16
    #endif
}

/// A section of the panel: its title, a figure beside it, and its card.
private struct PanelSection<Content: View>: View {
    let title: LocalizedStringKey
    var trailing: Text?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.inkSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if let trailing {
                    trailing
                        .font(.subheadline)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 4)
            content
        }
    }
}

/// How full Claude's context window is: a bar and the tokens, what fills it on a tap, a warning
/// when Claude Code is about to compact on its own, and for a session open on the Mac a way to
/// compact it now.
private struct ContextSection: View {
    let model: SessionModel
    let fill: ContextFill
    let isShown: Bool
    @State private var isOpen = false
    /// The bar has grown to its width since the panel came out; it starts from nothing each time.
    @State private var hasGrown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let compacting = model.isCompacting
        let breakdown = compacting ? nil : fill.breakdown
        let isOpen = isOpen && breakdown != nil
        let hot = fill.isNearlyFull && !compacting
        PanelSection(title: "Context", trailing: compacting ? nil : percentText(hot: hot)) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.smooth(duration: 0.3)) { self.isOpen.toggle() }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        if fill.tokens != nil || compacting {
                            ContextBar(
                                fill: fill,
                                breakdown: breakdown,
                                share: hasGrown ? (compacting ? 0.1 : fill.fraction) : 0,
                                isSplit: isOpen,
                                isHot: hot,
                                isSqueezing: compacting
                            )
                            .transition(.opacity)
                        }
                        caption(compacting: compacting, canOpen: breakdown != nil, isOpen: isOpen)
                        if hot {
                            Text("\(model.agentName) will compact the conversation soon")
                                .font(.footnote)
                                .foregroundStyle(.waitingInk)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, fill.tokens != nil || compacting ? 12 : 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                // Nothing to open: taps go nowhere, and the card keeps its colors, which a disabled
                // button would dim.
                .allowsHitTesting(breakdown != nil)
                .accessibilityElement(children: .ignore)
                .accessibilityRemoveTraits(breakdown == nil ? .isButton : [])
                .accessibilityLabel(spokenLabel(compacting: compacting))
                .accessibilityHint(breakdown == nil ? "" : isOpen ? String(localized: "Hide what fills the context") : String(localized: "Show what fills the context"))
                if isOpen, let breakdown {
                    ContextBreakdownList(breakdown: breakdown)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if model.canCompact, fill.tokens != nil, !compacting {
                    compactButton
                        .transition(.opacity)
                } else if model.desktop != nil, fill.tokens != nil, !compacting {
                    oldModNote
                        .transition(.opacity)
                }
            }
            .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
        }
        .animation(.smooth(duration: 0.35), value: hot)
        .animation(.smooth(duration: 0.35), value: compacting)
        .animation(.smooth(duration: 0.35), value: fill.tokens == nil)
        .task(id: isShown) {
            guard isShown, !reduceMotion else {
                hasGrown = isShown
                return
            }
            // Once the panel is laid out: begun as it appears, the animation would take the panel's
            // first layout along, its rows growing out of a narrow column.
            try? await Task.sleep(for: .seconds(0.35))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.8)) { hasGrown = true }
        }
    }

    /// `62 %`, warm once Claude Code is about to compact.
    private func percentText(hot: Bool) -> Text? {
        fill.percent.map { percent in
            Text("\(percent)\u{202F}%")
                .foregroundStyle(hot ? Color.waitingInk : Color.inkSecondary)
                .fontWeight(hot ? .semibold : .regular)
        }
    }

    @ViewBuilder
    private func caption(compacting: Bool, canOpen: Bool, isOpen: Bool) -> some View {
        if compacting {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    WorkingDot()
                    Text("Compacting the conversation")
                        .shimmering()
                }
                .font(.subheadline.weight(.medium))
                // Under the words, past the dot's column.
                Text("Usually 1–2 minutes")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .padding(.leading, 23)
            }
        } else if let used = fill.usedText {
            let compacts = fill.compactsText
            // One line while both fit; else where Claude compacts goes under how full it is, whole:
            // cut short, it says nothing.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    footnote(used)
                        .contentTransition(.numericText())
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let compacts {
                        footnote(compacts)
                            .lineLimit(1)
                    }
                    chevron(canOpen: canOpen, isOpen: isOpen)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        footnote(used)
                            .contentTransition(.numericText())
                            .frame(maxWidth: .infinity, alignment: .leading)
                        chevron(canOpen: canOpen, isOpen: isOpen)
                    }
                    if let compacts {
                        footnote(compacts)
                    }
                }
            }
        } else {
            Text("Shows up once \(model.agentName) answers")
                .font(.subheadline)
                .foregroundStyle(.inkSecondary)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.inkSecondary)
            .monospacedDigit()
    }

    private func chevron(canOpen: Bool, isOpen: Bool) -> some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.inkFaint)
            .rotationEffect(.degrees(isOpen ? 180 : 0))
            .opacity(canOpen ? 1 : 0)
    }

    /// Where the button would be, for a session whose mod is older than compacting from a phone:
    /// why there is none, and when there will be.
    private var oldModNote: some View {
        VStack(spacing: 0) {
            Divider()
            Label {
                Text("Can't compact from here: the session is open with an older version of the mod. It updates when Claude restarts on \(model.hostWord).")
            } icon: {
                Image(systemName: "arrow.down.and.line.horizontal.and.arrow.up")
                    .font(.system(size: 13, weight: .medium))
            }
            .font(.footnote)
            .foregroundStyle(.inkSecondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var compactButton: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                model.compact()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.and.line.horizontal.and.arrow.up")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 18)
                    Text("Compact Context")
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .tint(.accent)
            // Claude Code compacts between turns only.
            .disabled(model.desktop?.busy == true)
            .accessibilityHint(model.desktop?.busy == true ? String(localized: "Available once \(model.agentName) finishes the turn") : String(localized: "Like /compact on \(model.hostWord)"))
        }
    }

    private func spokenLabel(compacting: Bool) -> String {
        if compacting { return String(localized: "Compacting the conversation. Usually 1–2 minutes") }
        guard let percent = fill.percent, let used = fill.usedText else { return String(localized: "Shows up once \(model.agentName) answers") }
        let label = fill.isNearlyFull
            ? String(localized: "\(percent) percent full, \(used). \(model.agentName) will compact the conversation soon")
            : String(localized: "\(percent) percent full, \(used)")
        return [label, fill.compactsText].compactMap(\.self).joined(separator: ". ")
    }
}

/// The window as a bar: what fills it in one color, or in its parts, and what is free. Warm when
/// nearly full; while compacting it shrinks slowly and pulses.
private struct ContextBar: View {
    let fill: ContextFill
    let breakdown: ContextFill.Breakdown?
    /// How much of the bar is filled, from 0 to 1.
    let share: Double
    /// In its parts, a gap between them.
    let isSplit: Bool
    let isHot: Bool
    let isSqueezing: Bool
    @State private var isDim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Parts of what fills it, adding up to 1: the whole fill is the conversation's while the
        // Mac hasn't said what else is in it.
        let used = breakdown.map { Double(max($0.system + $0.tools + $0.messages, 1)) }
        let parts: [Double] = breakdown.map { [Double($0.system), Double($0.tools), Double($0.messages)].map { $0 / (used ?? 1) } } ?? [0, 0, 1]
        let gap: CGFloat = isSplit ? 2 : 0
        let colors: [Color] = isSplit ? [.vizSystem, .vizTools, .vizMessages] : Array(repeating: isHot ? .waiting : .vizMessages, count: 3)
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - gap * 3) * share
            HStack(spacing: gap) {
                ForEach(0..<3, id: \.self) { index in
                    Rectangle()
                        .fill(colors[index])
                        .frame(width: width * parts[index])
                }
                // Only the dimming repeats: an endless animation over the whole bar would take its
                // width and place along too.
                .animation(isDim ? .easeInOut(duration: 0.6).repeatForever(autoreverses: true) : .easeInOut(duration: 0.2)) {
                    $0.opacity(isDim ? 0.45 : 1)
                }
                Rectangle()
                    .fill(isSplit ? Color.fillMuted : isHot ? Color.waitingSoft : Color.accentSoft)
            }
        }
        .frame(height: 8)
        .overlay(alignment: .leading) {
            // Where Claude compacts on its own, once the bar has grown.
            if let mark = fill.compactFraction, share > 0, !isSqueezing {
                GeometryReader { geometry in
                    Rectangle()
                        .fill(Color.ink.opacity(0.5))
                        .frame(width: 2)
                        .offset(x: geometry.size.width * mark - 1)
                }
                .transition(.opacity)
            }
        }
        .clipShape(.rect(cornerRadius: 4))
        .animation(.smooth(duration: isSqueezing ? 2.6 : 0.4), value: share)
        .animation(.smooth(duration: 0.3), value: isSplit)
        .animation(.easeInOut(duration: 0.3), value: isHot)
        .onChange(of: isSqueezing, initial: true) { _, squeezing in
            isDim = squeezing && !reduceMotion
        }
        .accessibilityHidden(true)
    }
}

/// What fills the window, as `/context` counts it: each part with its color and tokens.
private struct ContextBreakdownList: View {
    let breakdown: ContextFill.Breakdown

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("System prompt", breakdown.system, color: .vizSystem)
            row("Tools", breakdown.tools, color: .vizTools)
            row("Messages", breakdown.messages, color: .vizMessages)
            row("Free space", breakdown.free, color: nil)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What fills the context")
    }

    private func row(_ name: LocalizedStringKey, _ tokens: Int, color: Color?) -> some View {
        HStack(spacing: 10) {
            Group {
                if let color {
                    RoundedRectangle(cornerRadius: 3).fill(color)
                } else {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(Color.inkFaint, lineWidth: 1.5)
                }
            }
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
            Text(name)
                .foregroundStyle(.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(ContextFill.amount(tokens))
                .foregroundStyle(.inkSecondary)
                .monospacedDigit()
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

/// The files the session's edits changed, each with its lines added and removed; a tap opens the
/// changes.
private struct FileRows: View {
    let files: [FileChanges]
    let open: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                if index > 0 {
                    Divider().padding(.leading, 44)
                }
                Button(action: open) {
                    row(file)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open the changes")
            }
        }
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func row(_ file: FileChanges) -> some View {
        let url = URL(fileURLWithPath: file.path)
        let folder = url.deletingLastPathComponent().relativePath
        return HStack(spacing: 12) {
            Image(systemName: "doc")
                .font(.system(size: 15))
                .foregroundStyle(.inkSecondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                if !folder.isEmpty, folder != "." {
                    Text(folder)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Self.diff(file.diff)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// `+62`, `+14 −2`, `−3`: only the side that changed.
    private static func diff(_ diff: DiffStat) -> Text {
        let added = Text("+\(diff.added)").foregroundStyle(.successInk)
        let removed = Text("−\(diff.removed)").foregroundStyle(.dangerInk)
        switch (diff.added > 0, diff.removed > 0) {
        case (true, true): return Text("\(added) \(removed)")
        case (false, true): return removed
        default: return added
        }
    }
}

/// Commands left running and agents: what each is for, and how it stands.
private struct TaskRows: View {
    let tasks: [BackgroundTask]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                if index > 0 {
                    Divider().padding(.leading, 44)
                }
                row(task)
            }
        }
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func row(_ task: BackgroundTask) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: task.kind == .agent ? "person.2" : "apple.terminal")
                .font(.system(size: 14))
                .foregroundStyle(.inkSecondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(2)
                if task.kind == .agent {
                    Text(task.detail.map { String(localized: "Agent · \($0)") } ?? String(localized: "Agent"))
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                } else if let detail = task.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                }
                state(task)
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func state(_ task: BackgroundTask) -> some View {
        switch task.state {
        case .running:
            HStack(spacing: 6) {
                WorkingDot(size: 8, column: 12)
                if let started = task.started {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Running · \(Self.elapsed(since: started, now: context.date))")
                            .foregroundStyle(.inkSecondary)
                            .monospacedDigit()
                    }
                } else {
                    Text("Running")
                        .foregroundStyle(.inkSecondary)
                }
            }
        case .done:
            Label {
                Text(Self.ended(String(localized: "Done"), task)).foregroundStyle(.inkSecondary)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.success)
            }
        case .failed:
            Label(Self.ended(task.exitCode.map { String(localized: "Failed, code \($0)") } ?? String(localized: "Failed"), task), systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(.dangerInk)
        case .stopped:
            Label(Self.ended(String(localized: "Stopped"), task), systemImage: "stop.circle")
                .foregroundStyle(.inkSecondary)
        }
    }

    /// `Done · 1 min 05 s`: how it ended, and how long it took when the transcript dates it.
    private static func ended(_ word: String, _ task: BackgroundTask) -> String {
        guard let started = task.started, let ended = task.ended else { return word }
        let seconds = max(1, Int(ended.timeIntervalSince(started).rounded()))
        let took = seconds < 60 ? String(localized: "\(seconds) s")
            : seconds < 3600 ? String(localized: "\(seconds / 60) min \(String(format: "%02d", seconds % 60)) s")
            : String(localized: "\(seconds / 3600) h \(String(format: "%02d", seconds % 3600 / 60)) min")
        return "\(word) · \(took)"
    }

    /// `0:42`, `12:05`, `1:02:10`.
    private static func elapsed(since start: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(start))
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// Nothing to show yet: what the panel will hold.
private struct EmptyPanel: View {
    let agentName: String

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.inkSecondary)
                .frame(width: 64, height: 64)
                .background(.surface, in: .rect(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            Text("Nothing here yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.ink)
                .padding(.top, 20)
            Text("\(agentName)'s tasks, changed files, background commands and agents will show up here.")
                .font(.subheadline)
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
        }
        .padding(.horizontal, 28)
        .accessibilityElement(children: .combine)
    }
}
