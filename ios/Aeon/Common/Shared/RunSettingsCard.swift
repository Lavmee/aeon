import AeonCore
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Model and effort, as the design's card over the chat that grows out of the composer's chip:
/// how hard Claude works on a slider, fast mode, back to the defaults, and the Mac's models on a
/// page of the card's own. Every change is the next run's and is remembered for what starts
/// later. It is drawn over the whole screen: the composer is hosted apart, inside the chat, and
/// can't draw past its own card.
struct RunSettingsCard: View {
    @Binding var choice: RunChoice
    let models: [ModelOption]
    /// Under the models: when the choice applies.
    let note: String
    /// In the window: across, the chip the card grows out of; its top, the composer's top edge,
    /// which the card stands above.
    let anchor: CGRect
    /// What the reset button goes back to: the Mac's defaults for a run of the phone's; for a
    /// session open on the Mac, what its own menu has.
    var baseline = RunChoice.standard
    /// A session open on the Mac: only its model and effort, which the phone puts over the Mac's
    /// for its requests (no fast mode or thinking switch there), and nothing kept for later runs.
    var isMacSession = false
    /// An agent with a host of its own, which keeps the session's model itself: nothing to reset
    /// to, its efforts named under the slider, and each model's provider beside it.
    var isHostedAgent = false
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var isShown = false
    @FocusState private var isFocused: Bool
    @State private var page = Page.main
    @State private var showsOthers = false
    @State private var resets = 0
    /// Which way the level's name rolls: up as the level rises.
    @State private var rises = true

    private enum Page { case main, models }

    private static let width: CGFloat = 338
    private static let gap: CGFloat = 14
    private static let row: CGFloat = 44
    /// The status bar and the navigation bar, and some air under them.
    private static let top: CGFloat = 120

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let chip = anchor.offsetBy(dx: -origin.x, dy: -origin.y)
            let width = min(Self.width, proxy.size.width - 32)
            // Under the screen's title, whose bar the card mustn't cover.
            let room = chip.minY - Self.gap - Self.top
            let height = height(room: room)
            ZStack(alignment: .topLeading) {
                // A tap beside the card closes it, as one beside a menu does.
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture(perform: close)
                    .accessibilityHidden(true)
                card(width: width, height: height, room: room)
                    .scaleEffect(isShown || reduceMotion ? 1 : 0.42,
                                 anchor: UnitPoint(x: (chip.midX - (proxy.size.width - width) / 2) / width, y: 1))
                    .offset(y: isShown || reduceMotion ? 0 : 18)
                    .blur(radius: isShown || reduceMotion ? 0 : 12)
                    .opacity(isShown ? 1 : 0)
                    .position(x: proxy.size.width / 2, y: chip.minY - Self.gap - height / 2)
            }
        }
        .ignoresSafeArea()
        #if os(macOS)
        // ← → move the slider on the Mac, toward its start and its end; esc closes the card.
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.leftArrow) { stepEffort(layoutDirection == .rightToLeft ? 1 : -1) }
        .onKeyPress(.rightArrow) { stepEffort(layoutDirection == .rightToLeft ? -1 : 1) }
        .onKeyPress(.escape) {
            close()
            return .handled
        }
        #endif
        .onAppear {
            isFocused = true
        }
        // Once the card is laid out where it goes: begun as it appears, the spring would take its
        // first layout along and fly it in from the corner.
        .task {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.55, bounce: 0.3)) { isShown = true }
        }
    }

    // MARK: The card

    private func card(width: CGFloat, height: CGFloat, room: CGFloat) -> some View {
        ZStack(alignment: .top) {
            if page == .main {
                mainPage
                    .transition(.offset(x: -width * 0.3).combined(with: .opacity))
            } else {
                modelsPage(listHeight: max(Self.row, min(CGFloat(rowCount) * Self.row, room - 86)))
                    .transition(.offset(x: width * 0.4).combined(with: .opacity))
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .background(.popover, in: .rect(cornerRadius: 26, style: .continuous))
        .clipShape(.rect(cornerRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 20, y: 12)
        .shadow(color: .black.opacity(0.06), radius: 5, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model & Effort")
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
    }

    /// The design's heights: the main page with and without fast mode's line, the list by its rows.
    private func height(room: CGFloat) -> CGFloat {
        switch page {
        case .main: hasSlider ? 134 + (isFast ? 24 : 0) + (hasCaptions ? 22 : 0) : 76
        case .models: min(48 + CGFloat(rowCount) * Self.row + 38, max(room, 48 + Self.row + 38))
        }
    }

    private var rowCount: Int {
        let (main, others) = ModelChoice.split(models)
        return 1 + main.count + (others.isEmpty ? 0 : 1) + (showsOthers ? others.count : 0)
    }

    // MARK: Effort

    private var levels: [String] { choice.levels(in: models) }
    private var level: String? { choice.level(in: models) }
    private var isFast: Bool { choice.isFast(in: models) }
    private var hasFast: Bool { !isMacSession && choice.option(in: models)?.fastMode == true }
    /// A model without effort thinks or not by a switch the Mac's session doesn't take from here.
    private var hasSlider: Bool { !levels.isEmpty || !isMacSession }
    /// Another agent's levels aren't Claude Code's five: the slider names its ends and middle.
    private var hasCaptions: Bool { isHostedAgent && levels.count > 1 }

    /// The slider's stops: the model's levels, or thinking off and on.
    private var effortStops: Int { levels.isEmpty ? 2 : levels.count }
    private var effortIndex: Int { level.flatMap { levels.firstIndex(of: $0) } ?? (choice.thinking ? 1 : 0) }

    private func pickEffort(_ index: Int) {
        if levels.isEmpty {
            update { $0.thinking = index == 1 }
        } else {
            update { $0 = $0.setting(level: levels[index], in: models) }
        }
    }

    /// One stop along the slider, from a key; past either end, nothing.
    private func stepEffort(_ delta: Int) -> KeyPress.Result {
        guard page == .main, hasSlider else { return .ignored }
        let next = effortIndex + delta
        if (0..<effortStops).contains(next) { pickEffort(next) }
        return .handled
    }

    /// Nothing differs from what the reset button goes back to.
    private var isBaseline: Bool {
        choice.model == baseline.model && level == baseline.level(in: models) && isFast == baseline.isFast(in: models)
            && (!levels.isEmpty || choice.thinking == baseline.thinking)
    }

    private var title: String {
        if let level { return Effort.title(level) }
        if isMacSession { return String(localized: "No Effort Levels") }
        return choice.thinking ? String(localized: "Thinking On") : String(localized: "Thinking Off")
    }

    private var mainPage: some View {
        VStack(spacing: 0) {
            header
            if isFast {
                Text("Fast mode: quicker, but costs more")
                    .font(.system(size: 13))
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
                    .frame(height: 18)
                    .padding(.top, 6)
                    .transition(.opacity.combined(with: .offset(y: -6)))
            }
            if hasSlider {
                EffortSlider(
                    count: effortStops,
                    index: effortIndex,
                    isMax: level == "max",
                    label: levels.isEmpty ? String(localized: "Thinking") : String(localized: "Effort"),
                    value: title,
                    onPick: pickEffort
                )
                .padding(.top, 14)
                if hasCaptions {
                    captions
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 16)
    }

    /// The first, middle and last levels' names under the slider; the slider's value says the
    /// picked one.
    private var captions: some View {
        let picks = levels.count > 2 ? [0, (levels.count - 1) / 2, levels.count - 1] : [0, levels.count - 1]
        return HStack(spacing: 0) {
            ForEach(Array(picks.enumerated()), id: \.offset) { place, index in
                if place > 0 { Spacer(minLength: 4) }
                Text(Effort.title(levels[index]))
                    .lineLimit(1)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.inkSecondary)
        .padding(.top, 6)
        .padding(.horizontal, 2)
        .frame(height: 22, alignment: .bottom)
        .accessibilityHidden(true)
    }

    private var header: some View {
        ZStack(alignment: .top) {
            VStack(spacing: -3) {
                RollingTitle(text: title, rises: rises, sheen: level == "max", isQuiet: level == nil && !hasSlider)
                    .frame(height: 25)
                Button {
                    withAnimation(.smooth(duration: 0.45)) { page = .models }
                } label: {
                    HStack(spacing: 3) {
                        Text(ModelChoice.title(choice.model, in: models))
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 15))
                    .foregroundStyle(.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Model: \(ModelChoice.title(choice.model, in: models))")
                .accessibilityHint("Changes the model")
            }
            .padding(.horizontal, 44)
            HStack {
                fastButton
                Spacer()
                if !isHostedAgent {
                    resetButton
                }
            }
            .padding(.horizontal, -6)
            .offset(y: -10)
        }
        .frame(height: 46, alignment: .top)
    }

    private var fastButton: some View {
        Button {
            update { $0.fast.toggle() }
        } label: {
            Image(systemName: isFast ? "bolt.fill" : "bolt")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(isFast ? Color.accent : Color.inkSecondary)
                .symbolEffect(.bounce, value: isFast)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(hasFast ? 1 : 0)
        .scaleEffect(hasFast ? 1 : 0.5)
        .disabled(!hasFast)
        .accessibilityHidden(!hasFast)
        .accessibilityLabel("Fast Mode")
        .accessibilityValue(isFast ? Text("On") : Text("Off"))
    }

    private var resetButton: some View {
        Button {
            resets += 1
            update { $0 = baseline }
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.inkSecondary)
                .symbolEffect(.rotate.counterClockwise, value: resets)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(isBaseline ? 0.3 : 1)
        .disabled(isBaseline)
        .accessibilityLabel(isMacSession ? Text("Reset to the Menu on Mac") : Text("Reset to Default"))
    }

    // MARK: Models

    private func modelsPage(listHeight: CGFloat) -> some View {
        let (main, others) = ModelChoice.split(models)
        let pickedOther = others.first { $0.value == choice.model }
        return VStack(spacing: 0) {
            ZStack {
                Text("Model")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.ink)
                    .accessibilityAddTraits(.isHeader)
                HStack {
                    Button {
                        withAnimation(.smooth(duration: 0.45)) {
                            page = .main
                            showsOthers = false
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.accent)
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    Spacer()
                }
                .padding(.leading, 6)
            }
            .frame(height: 48)
            .overlay(alignment: .bottom) {
                Rectangle().fill(.line).frame(height: 0.5)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ModelRow(name: String(localized: "Default"), trailing: ModelChoice.defaultName(in: models), isOn: choice.model == nil) {
                        pick(nil)
                    }
                    ForEach(main) { option in
                        ModelRow(name: option.displayName, trailing: isHostedAgent && !option.description.isEmpty ? option.description : nil,
                                 isOn: choice.model == option.value) { pick(option.value) }
                    }
                    if !others.isEmpty {
                        Button {
                            withAnimation(.smooth(duration: 0.45)) { showsOthers.toggle() }
                        } label: {
                            HStack(spacing: 8) {
                                Color.clear.frame(width: 22)
                                Text("Other Models")
                                    .font(.system(size: 17))
                                    .foregroundStyle(.ink)
                                Spacer(minLength: 8)
                                if !showsOthers, let pickedOther {
                                    Text(pickedOther.displayName)
                                        .font(.system(size: 15))
                                        .foregroundStyle(.inkSecondary)
                                }
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.inkFaint)
                                    .rotationEffect(.degrees(showsOthers ? 180 : 0))
                            }
                            .padding(.leading, 12)
                            .padding(.trailing, 16)
                            .frame(height: Self.row)
                            .contentShape(.rect)
                        }
                        .buttonStyle(RowPress())
                        .accessibilityValue(showsOthers ? String(localized: "Expanded") : (pickedOther?.displayName ?? ""))
                        if showsOthers {
                            VStack(spacing: 0) {
                                ForEach(others) { option in
                                    ModelRow(name: option.displayName, trailing: nil, isOn: choice.model == option.value) { pick(option.value) }
                                }
                            }
                            .transition(.opacity)
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: listHeight)
            Text(note)
                .font(.system(size: 13))
                .foregroundStyle(.inkSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EdgeInsets(top: 8, leading: 16, bottom: 12, trailing: 16))
        }
    }

    /// Another model, and back to the slider once its tick is seen.
    private func pick(_ value: String?) {
        update { $0 = $0.picking(value, in: models) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(340))
            withAnimation(.smooth(duration: 0.45)) {
                page = .main
                showsOthers = false
            }
        }
    }

    // MARK: Changes

    /// The run's choice changed, with a spring, and remembered for what starts next.
    private func update(_ change: (inout RunChoice) -> Void) {
        var next = choice
        change(&next)
        guard next != choice else { return }
        if let old = level.flatMap(Effort.rank), let new = next.level(in: models).flatMap(Effort.rank) {
            rises = new >= old
        } else {
            rises = next.thinking
        }
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.5, bounce: 0.3)) {
            choice = next
        }
        if !isMacSession {
            RunChoice.lastPicked = next
        }
    }

    private func close() {
        withAnimation(.easeIn(duration: 0.2)) {
            isShown = false
        } completion: {
            onClose()
        }
    }
}

/// The level's name, rolling up as it rises and down as it falls, the one leaving blurred; at
/// "Max" a sheen runs over it.
private struct RollingTitle: View {
    let text: String
    let rises: Bool
    let sheen: Bool
    /// Not a level: no effort to pick.
    var isQuiet = false

    var body: some View {
        ZStack {
            label
                .id(text)
                .transition(.asymmetric(
                    insertion: .modifier(active: Roll(y: rises ? 25 : -25), identity: Roll(y: 0)),
                    removal: .modifier(active: Roll(y: rises ? -25 : 25), identity: Roll(y: 0))
                ))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 25)
        .clipped()
        .accessibilityElement()
        .accessibilityLabel(text)
    }

    @ViewBuilder private var label: some View {
        let text = Text(text)
            .font(.system(size: 20, weight: .semibold))
            .tracking(-0.45)
        if sheen {
            text.foregroundStyle(.clear)
                .overlay { Sheen(colors: [.accent, .vizSystem, .accent]).mask(text) }
        } else {
            text.foregroundStyle(isQuiet ? Color.inkSecondary : Color.accent)
        }
    }

    private struct Roll: ViewModifier {
        let y: CGFloat
        func body(content: Content) -> some View {
            content
                .offset(y: y)
                .blur(radius: y == 0 ? 0 : 4)
                .opacity(y == 0 ? 1 : 0)
        }
    }
}

/// The effort as stops on a track: the thumb jumps from one to the next with a spring and a
/// click, the fill follows it and the stops under it turn white. Tapped or dragged anywhere.
struct EffortSlider: View {
    /// 2 to 7 stops.
    let count: Int
    let index: Int
    var isMax = false
    let label: String
    let value: String
    let onPick: (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging = false

    private static let thumb: CGFloat = 44

    var body: some View {
        GeometryReader { proxy in
            let last = max(count - 1, 1)
            let step = (proxy.size.width - Self.thumb) / CGFloat(last)
            let x = CGFloat(min(index, count - 1)) * step
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.fillMuted)
                    .frame(height: 40)
                Capsule()
                    .fill(.accentFill)
                    .overlay {
                        if isMax {
                            Sheen(colors: [.accentFill, .vizSystem, .accentFill])
                                .transition(.opacity)
                        }
                    }
                    .clipShape(.capsule)
                    .frame(width: x + Self.thumb, height: 40)
                // Seven always: a model with fewer levels moves them apart, and the rest go.
                ForEach(0..<7, id: \.self) { stop in
                    Circle()
                        .fill(stop < index ? Color.white.opacity(0.75) : Color.inkFaint)
                        .frame(width: 6, height: 6)
                        .offset(x: CGFloat(min(stop, count - 1)) * step + Self.thumb / 2 - 3)
                        .opacity(stop < count ? 1 : 0)
                }
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.16), radius: 4, y: 3)
                    .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                    .frame(width: Self.thumb, height: Self.thumb)
                    .scaleEffect(isDragging && !reduceMotion ? 1.1 : 1)
                    .offset(x: x)
            }
            .frame(height: Self.thumb)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !isDragging {
                            withAnimation(.spring(duration: 0.25, bounce: 0.4)) { isDragging = true }
                        }
                        let stop = Int(((drag.location.x - Self.thumb / 2) / step).rounded())
                        let clamped = max(0, min(count - 1, stop))
                        if clamped != index { onPick(clamped) }
                    }
                    .onEnded { _ in
                        withAnimation(.spring(duration: 0.25, bounce: 0.4)) { isDragging = false }
                    }
            )
        }
        .frame(height: Self.thumb)
        .sensoryFeedback(.selection, trigger: index)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: if index < count - 1 { onPick(index + 1) }
            case .decrement: if index > 0 { onPick(index - 1) }
            @unknown default: break
            }
        }
    }
}

/// A gradient running sideways without end: the design's sheen over the highest level.
struct Sheen: View {
    /// One period of it, its first color the same as its last.
    let colors: [Color]
    var period: Double = 3.2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            TimelineView(.animation(paused: reduceMotion)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                // Two periods side by side, moved one width over a period, meet themselves.
                LinearGradient(colors: colors + colors.dropFirst(), startPoint: .leading, endPoint: .trailing)
                    .frame(width: width * 2, height: proxy.size.height)
                    .offset(x: -width * phase)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

/// A model in the card's list, ticked when it is the one.
private struct ModelRow: View {
    let name: String
    let trailing: String?
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.accent)
                    .opacity(isOn ? 1 : 0)
                    .scaleEffect(isOn ? 1 : 0.4)
                    .frame(width: 22)
                Text(name)
                    .font(.system(size: 17))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 15))
                        .foregroundStyle(.inkSecondary)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 16)
            .frame(height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(RowPress())
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A row darkens while pressed, as a list's does.
private struct RowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Rectangle().fill(configuration.isPressed ? Color.fillMuted : .clear))
    }
}

/// The chip in the composer: the model, and how hard it works as a small gauge, or a bulb for a
/// model without effort that thinks.
struct ModelChipLabel: View {
    let title: String
    /// The level's place, 0 to 4 for Claude Code's five, under 0 for the levels under them; none
    /// for a model without effort.
    let rank: Int?
    let thinks: Bool
    let isOpen: Bool
    /// The phone put it over what the Mac's menu has.
    var fromPhone = false

    var body: some View {
        HStack(spacing: 5) {
            if fromPhone {
                Image(systemName: "iphone")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.accent)
            }
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            if let rank {
                Capsule()
                    .fill(.inkFaint)
                    .frame(width: 18, height: 6)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(.foreground)
                            // The levels under Claude Code's lowest draw as its lowest.
                            .frame(width: 6 + 3 * CGFloat(max(rank, 0)), height: 6)
                    }
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
            } else if thinks {
                Image(systemName: "lightbulb")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.accent)
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(isOpen ? Color.ink : Color.inkSecondary)
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(Capsule().fill(isOpen ? Color.fillMuted : .clear))
        .frame(minHeight: 44)
        .contentShape(.rect)
        .animation(.spring(duration: 0.45, bounce: 0.3), value: rank)
        .animation(.easeOut(duration: 0.2), value: isOpen)
    }
}

/// Where a view is in its window, read when asked. SwiftUI's global space is its host's, and the
/// composer is hosted apart from the screen the card is drawn on.
@MainActor
final class WindowFrame {
    #if os(iOS)
    fileprivate weak var view: UIView?
    #else
    fileprivate weak var view: NSView?
    #endif

    var current: CGRect? {
        guard let view, let window = view.window else { return nil }
        let rect = view.convert(view.bounds, to: nil)
        #if os(iOS)
        return rect
        #else
        // A Mac window counts from its bottom; SwiftUI from the top of its content.
        guard let content = window.contentView else { return nil }
        return CGRect(x: rect.minX, y: content.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        #endif
    }
}

extension EnvironmentValues {
    /// The composer card's place in the window, for what it holds to tell a card over the chat.
    @Entry var composerFrame: WindowFrame?
}

/// Puts a plain view behind the content for `WindowFrame` to read.
#if os(iOS)
struct WindowFrameProbe: UIViewRepresentable {
    let frame: WindowFrame

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        frame.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        frame.view = view
    }
}
#else
struct WindowFrameProbe: NSViewRepresentable {
    let frame: WindowFrame

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        frame.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        frame.view = view
    }
}
#endif
