import AeonCore
import SwiftUI

/// Under the chat: while Claude asks, the card with its question in place of the field, where a
/// thumb reaches it; otherwise the field, and over it, while Claude works, what it does now and
/// its plan. A session open on the Mac runs with that Claude's settings, so the field has none.
struct SessionComposer: View {
    @Bindable var model: SessionModel
    @State private var text = ""
    @State private var attachments = ComposerAttachments()

    var body: some View {
        VStack(spacing: 6) {
            if let request = model.pendingPrompt {
                #if os(macOS)
                MacPromptStack(model: model, request: request) { card(for: request) }
                    .transition(DecisionMotion(model: model, follows: false))
                #else
                PromptStack(waiting: model.openPrompts.count) { card(for: request) }
                    .id(request.requestId)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                #endif
            } else {
                if model.isOffline {
                    OfflineBanner(model: model)
                } else if let since = model.agentStartingSince {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        AgentStartingBar(text: String(localized: "\(model.agentProduct) is starting on \(model.hostName)…"),
                                         since: since, now: context.date)
                    }
                    .transition(.opacity)
                } else if model.agentOpened {
                    AgentOpenedBar(text: String(localized: "\(model.agentProduct) is open on \(model.hostWord) in the background"))
                        .transition(.opacity)
                } else if model.desktop?.hookControl == "stopping" {
                    Text("Stop requested. Running commands may still finish.")
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                } else if model.waitsInAgentWindow {
                    AgentWindowBar(agent: model.agent, product: model.agentProduct)
                } else if model.needsClock {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        RunStatusBar(model: model, now: context.date)
                    }
                }
                ComposerCard(placeholder: placeholder, text: $text, action: action,
                             onSend: send, onStop: model.interrupt, attachments: attachments, commands: model.commands,
                             isFast: model.desktop == nil && model.choice.isFast(in: models)) {
                    AttachButton(attachments: attachments)
                    if let settings = model.desktop?.settings {
                        MacSettingsButtons(model: model, settings: settings, models: models)
                    } else if let desktop = model.desktop {
                        // A mod of before tells nothing of them.
                        (desktop.surface == "terminal" ? Text("Open in Terminal — uses its settings") : Text("Open on \(model.hostWord) — uses its settings"))
                            .font(.subheadline)
                            .foregroundStyle(.inkSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 4)
                    } else if !model.isHostedAgent {
                        // Another agent's session takes its settings in its own window, which isn't
                        // open yet; a run of the phone's is Claude Code's.
                        RunSettingsButtons(agent: model.agentInfo, mode: $model.mode, choice: model.choice, models: models,
                                           card: $model.runSettingsAnchor)
                    }
                }
            }
        }
        .animation(.smooth(duration: 0.35), value: model.pendingPrompt?.requestId)
        .animation(.smooth(duration: 0.35), value: model.agentStartingSince == nil)
        .animation(.smooth(duration: 0.35), value: model.agentOpened)
        .composerBackdrop()
    }

    @ViewBuilder
    private func card(for request: PermissionRequest) -> some View {
        switch request.ask.kind {
        case .questions:
            QuestionCard(request: request)
        case .plan:
            PlanDecisionCard(request: request)
        case .permission, .unknown:
            DecisionCard(request: request, cwd: model.cwd, counter: model.promptCounter)
        }
    }

    private var models: [ModelOption] {
        model.models
    }

    private var placeholder: String {
        if model.isOffline { return String(localized: "Will send when the connection is back") }
        if model.agentStartingSince != nil { return String(localized: "Wait while \(model.agentProduct) opens…") }
        if model.codexQueueOnly, model.desktop?.busy == true { return String(localized: "After this turn") }
        return isBusy ? String(localized: "Add a note for \(model.agentName)…") : String(localized: "Reply to \(model.agentName)…")
    }

    private var isBusy: Bool {
        guard let kind = model.status(now: .now)?.kind else { return false }
        return kind == .working || kind == .macWorking || kind == .macWaiting || kind == .macBusy || kind == .starting
    }

    /// Stop while Claude works and nothing is written or picked; otherwise send, once there is
    /// something to and the files are on the Mac.
    private var action: ComposerAction {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if model.canInterrupt, !hasText, attachments.isEmpty, let kind = model.status(now: .now)?.kind, kind == .working || kind == .macWorking || kind == .macWaiting {
            return .stop
        }
        let hasContent = hasText || !attachments.paths.isEmpty
        return .send(enabled: hasContent && !attachments.isUploading && model.canSend)
    }

    private func send() {
        guard model.canSend, !attachments.isUploading else { return }
        model.send(AttachedFiles.message(text, paths: attachments.paths))
        text = ""
        attachments.clear()
    }
}

/// Claude's question over the field, with the ones waiting behind it as cards peeking over its top.
private struct PromptStack<Card: View>: View {
    /// How many wait, this one included.
    let waiting: Int
    @ViewBuilder let card: Card

    var body: some View {
        ZStack(alignment: .top) {
            if waiting > 2 {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.surfaceRaised.mix(with: .chatPage, by: 0.5))
                    .frame(height: 60)
                    .padding(.horizontal, 22)
                    .transition(.opacity)
            }
            if waiting > 1 {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.surfaceRaised)
                    .frame(height: 60)
                    .padding(.horizontal, 11)
                    .padding(.top, 8)
                    .transition(.opacity)
            }
            card
                .padding(.top, waiting > 1 ? 16 : 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityHint(waiting > 1 ? String(localized: "\(waiting - 1) more requests after this one") : "")
        .padding(.horizontal, ComposerMetrics.inset)
        .padding(.bottom, 8)
        .animation(.smooth(duration: 0.35), value: waiting)
    }
}

#if os(macOS)
/// Claude's questions on the Mac, as the design stacks them: the ones waiting behind as cards
/// peeking over the top, a step smaller and fainter each. The card answered leaves (see
/// `DecisionMotion`) and the next comes forward out of the stack to its full size.
private struct MacPromptStack<Card: View>: View {
    let model: SessionModel
    let request: PermissionRequest
    @ViewBuilder let card: Card

    /// How far each card behind shows over the one before it.
    private var peek: CGFloat { 9 }

    var body: some View {
        let behind = min(model.openPrompts.count - 1, 2)
        card
            .id(request.requestId)
            .transition(DecisionMotion(model: model, follows: true))
            .background(alignment: .top) {
                ZStack(alignment: .top) {
                    ForEach([2, 1], id: \.self) { depth in
                        if depth <= behind {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .fill(.surface)
                                .scaleEffect(1 - 0.035 * CGFloat(depth), anchor: .top)
                                .offset(y: -peek * CGFloat(depth))
                                .opacity(depth == 1 ? 0.75 : 0.45)
                                .transition(.opacity)
                        }
                    }
                }
            }
            .padding(.top, peek * CGFloat(max(behind, 0)))
            .accessibilityElement(children: .contain)
            .accessibilityHint(behind > 0 ? String(localized: "\(model.openPrompts.count - 1) more requests after this one") : "")
            .padding(.horizontal, ComposerMetrics.inset)
            .padding(.bottom, 8)
            .animation(.smooth(duration: 0.35), value: behind)
    }
}

/// How a card with Claude's question comes and goes on the Mac, as the design has it: the first
/// rises 4 pt into place over the field, the next comes forward out of the stack; an answered one
/// drops away, a denied one goes to the left.
struct DecisionMotion: Transition {
    let model: SessionModel
    /// The card comes out of the stack, after one answered: from where it peeked.
    let follows: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let leaving = phase == .didDisappear
        // The answer is known only as the card goes: read now, not when it was drawn.
        let denied = leaving && model.deniedLast
        let scale: CGFloat = phase.isIdentity ? 1 : leaving ? 0.97 : follows ? 0.965 : 1
        let y: CGFloat = phase.isIdentity || denied ? 0 : leaving ? 26 : follows ? -9 : 4
        content
            .scaleEffect(scale, anchor: .top)
            .offset(x: denied ? -30 : 0, y: y)
            .opacity(phase.isIdentity ? 1 : !leaving && follows ? 0.75 : 0)
    }
}
#endif

/// Over the field while the Mac is away: what is wrong, what to check, and a try again now.
/// The agent's app opening on the Mac for the session, and for how long.
private struct AgentStartingBar: View {
    let text: String
    let since: Date
    let now: Date

    var body: some View {
        HStack(spacing: 10) {
            WorkingDot()
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Duration.seconds(max(0, now.timeIntervalSince(since))).formatted(.time(pattern: .minuteSecond)))
                .font(.subheadline)
                .foregroundStyle(.inkSecondary)
                .monospacedDigit()
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(.surface, in: .capsule)
        .accessibilityElement(children: .combine)
        .padding(.horizontal, ComposerMetrics.inset)
    }
}

/// The agent's app opened in the background for the session: shown for a moment.
private struct AgentOpenedBar: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 17))
                .foregroundStyle(.successInk)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(.surface, in: .capsule)
        .accessibilityElement(children: .combine)
        .padding(.horizontal, ComposerMetrics.inset)
        .onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}

/// A decision left to the agent's own window, which hasn't answered it yet.
private struct AgentWindowBar: View {
    let agent: String?
    let product: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "display")
                .font(.system(size: 16))
                .foregroundStyle(AgentStyle(agent).ink)
                .accessibilityHidden(true)
            Text("Answer in the \(product) window")
                .font(Self.font)
                .foregroundStyle(.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .background(.surface, in: .rect(cornerRadius: Self.radius, style: .continuous))
        .accessibilityElement(children: .combine)
        .padding(.horizontal, ComposerMetrics.inset)
    }

    #if os(macOS)
    private static let font = Font.system(size: 13, weight: .medium)
    private static let radius: CGFloat = 14
    #else
    private static let font = Font.subheadline.weight(.medium)
    private static let radius: CGFloat = 20
    #endif
}

private struct OfflineBanner: View {
    let model: SessionModel

    var body: some View {
        HStack(spacing: 8) {
            if model.isReconnecting {
                HStack(spacing: 10) {
                    WorkingDot()
                    Text("Reconnecting to \(model.hostName)…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Can't reach \(model.hostWord)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.waitingInk)
                    (model.pairedHost?.isMac == false ? Text("Check that aeond is running on it") : Text("Check that the Mac isn't asleep"))
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button("Retry") { model.reconnect() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.accent)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .frame(minHeight: 58)
        .background(.waitingSoft, in: .rect(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, ComposerMetrics.inset)
        .animation(.smooth(duration: 0.25), value: model.isReconnecting)
    }
}

/// Over the field while Claude works: the step of its plan it is on, or what it does, how many
/// steps are behind it and for how long it has been at it. The plan opens over it on a tap.
private struct RunStatusBar: View {
    let model: SessionModel
    let now: Date
    @State private var isPlanOpen = false

    var body: some View {
        let plan = model.plan
        let current = plan.firstIndex { $0.status == .inProgress } ?? plan.firstIndex { $0.status == .pending }
        let showsPlan = current != nil
        // Claude's plan, while it works on it; what it does now is the chat's last row. Without the
        // Mac the banner over the field says so instead.
        if let status = model.status(now: now), status.kind != .waiting, status.kind != .offline, showsPlan {
            // The plan stays laid out, closed as well, and opens and closes by its height (see
            // `Unfolding`): a view inserted or removed with a transition changes the composer's
            // height in one step. No spacing of the stack's: the plan brings its own gap, so
            // closed it takes no room at all.
            VStack(spacing: 0) {
                Unfolding(fraction: isPlanOpen ? 1 : 0) {
                    PlanList(plan: plan)
                        .padding(.bottom, 6)
                }
                .clipped()
                .opacity(isPlanOpen ? 1 : 0)
                // Closed, it is still laid out under the bar and the field, only cut off.
                .allowsHitTesting(isPlanOpen)
                .accessibilityHidden(!isPlanOpen)
                Button {
                    guard showsPlan else { return }
                    withAnimation(.smooth(duration: 0.3)) { isPlanOpen.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        WorkingDot()
                        Text(showsPlan ? current.map { plan[$0].activeText } ?? status.text : status.text)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.ink)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(trailing(status: status, step: showsPlan ? current.map { $0 + 1 } : nil, of: plan.count))
                            .font(.subheadline)
                            .foregroundStyle(.inkSecondary)
                            .monospacedDigit()
                        if showsPlan {
                            // Turned rather than swapped: the old symbol, fading out, was left
                            // where it stood in the composer's host, and rose with its top edge.
                            Image(systemName: "chevron.up")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.inkSecondary)
                                .rotationEffect(.degrees(isPlanOpen ? 180 : 0))
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(.surface, in: .capsule)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsPlan ? (isPlanOpen ? String(localized: "Plan open") : String(localized: "Plan collapsed")) : "")
            }
            .padding(.horizontal, ComposerMetrics.inset)
            .animation(.smooth(duration: 0.2), value: status.text)
        }
    }

    /// `4 of 5 · 0:43`, or only the time.
    private func trailing(status: SessionStatus, step: Int?, of count: Int) -> String {
        let elapsed = status.since.map { since -> String in
            let seconds = max(0, now.timeIntervalSince(since))
            return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
        }
        return [step.map { String(localized: "\($0) of \(count)") }, elapsed].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Its one view, as tall as `fraction` of it: the top of the view, the rest cut off below, so the
/// plan comes up out of the bar under it and goes back down into it.
///
/// The composer is the chat's accessory: the SDK measures it and sets that height on its UIKit
/// host at once, with no animation, and moves the history and its fade with it. A height changed
/// in one step — the plan inserted or removed with a transition — moved them in one step: the
/// history jumped, the field and the bar jumped up and slid back down as SwiftUI animated inside
/// a host already grown, and a closing plan fell behind the field. Animatable, this layout is laid
/// out again on every frame of the animation, and the SDK follows the height frame by frame.
private struct Unfolding: Layout {
    var fraction: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let size = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: size.height * max(0, fraction))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        view.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

/// Claude's plan: done, under way, ahead.
struct PlanList: View {
    let plan: [PlanItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(plan.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 10) {
                    icon(item.status)
                        .frame(width: 16)
                    Text(item.text)
                        .font(.subheadline.weight(item.status == .inProgress ? .semibold : .regular))
                        .foregroundStyle(item.status == .inProgress ? Color.ink : Color.inkSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.surface, in: .rect(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder
    private func icon(_ status: PlanItem.Status) -> some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.success)
                .accessibilityLabel("Completed")
        case .inProgress:
            WorkingDot(size: 8, column: 16, label: String(localized: "Under way"))
        case .pending:
            Image(systemName: "circle")
                .foregroundStyle(.inkFaint)
                .accessibilityLabel("To do")
        }
    }
}
