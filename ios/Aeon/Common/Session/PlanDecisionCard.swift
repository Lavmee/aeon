import AeonCore
import SwiftUI

/// Whether to start on Claude's plan, in place of the field: the mode to go on in, and the plan
/// sent back with what to change. The plan itself is in the chat, over the card. A plan of the
/// Mac's own Claude starts on the Mac alone: leaving plan mode is its card's to do, so here it is
/// sent back or handed to the Mac.
struct PlanDecisionCard: View {
    @Environment(SessionModel.self) private var model
    let request: PermissionRequest
    /// The mode picked to go on in; the first the agent offers until one is.
    @State private var picked: String?
    @State private var isRefining = false
    @State private var note = ""
    @FocusState private var isNoteFocused: Bool

    /// The modes the agent lets a plan go on in, as it names them.
    private var modes: [String] { request.ask.approvalModes ?? [] }

    private var mode: String? { picked ?? modes.first }

    private func name(_ mode: String) -> String {
        model.agentInfo?.modeName(mode) ?? mode
    }

    /// What a mode means once the plan is approved in it.
    private func meaning(_ mode: String) -> String? {
        guard let agent = model.agentInfo, let known = agent.mode(mode) else { return nil }
        if model.isHostedAgent { return agent.meaning(of: known) }
        return switch known.kind {
        case .ask: String(localized: "Asks before each edit")
        case .acceptEdits: String(localized: "Commands still ask first")
        default: agent.meaning(of: known)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isRefining {
                refining
            } else {
                deciding
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 28, style: .continuous))
        .sensoryFeedback(.selection, trigger: isRefining)
    }

    @ViewBuilder
    private var deciding: some View {
        // Claude's plan in a session on the Mac starts at its card there alone; an agent that shows
        // its decisions in its own window too takes the plan from here as well.
        let onMac = model.isFromMac(request) && !model.decidesBeside
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checklist")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.waiting)
                .frame(width: 32, height: 32)
                .background(.waitingSoft, in: .rect(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Start on this plan?")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                if onMac {
                    Text("It can only be started on \(model.hostWord)")
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                } else if model.turnChanges() == nil {
                    Text("\(model.agentName) hasn't changed anything yet")
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)

        if !onMac, let mode {
            modeMenu(mode)
        }

        HStack(spacing: 10) {
            Button {
                withAnimation(.smooth(duration: 0.35)) { isRefining = true }
                isNoteFocused = true
            } label: {
                Text("Revise")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.surfaceRaised, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .macShortcut(.escape)
            Button {
                if onMac {
                    model.passToMac(request)
                } else {
                    model.answer(request, .approve(mode: mode))
                }
            } label: {
                (onMac ? Text(verbatim: model.decideElsewhere) : Text("Start"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .macShortcut(.return)
        }

        if model.decidesBeside, model.isFromMac(request) {
            BesideNote(agent: model.agent, product: model.agentProduct, hostWord: model.hostWord)
            DecisionLink(title: model.decideElsewhere) { model.passToMac(request) }
        }
    }

    /// The mode the plan goes on in.
    private func modeMenu(_ mode: String) -> some View {
        Menu {
            ForEach(modes, id: \.self) { option in
                Toggle(isOn: Binding(get: { mode == option }, set: { if $0 { picked = option } })) {
                    Text(name(option))
                    if let meaning = meaning(option) { Text(meaning) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text("Mode")
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(name(mode))
                    .fontWeight(.medium)
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.inkSecondary)
            }
            .font(.subheadline)
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(height: 44)
            .background(.chatPage, in: .rect(cornerRadius: 14, style: .continuous))
            .contentShape(.rect(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        // As listed, though it opens upward from the bottom of the screen.
        .menuOrder(.fixed)
        .accessibilityLabel("Mode after the plan")
        .accessibilityValue(name(mode))
    }

    @ViewBuilder
    private var refining: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What should change in the plan?")
                .font(.body.weight(.semibold))
                .foregroundStyle(.ink)
                .padding(.horizontal, 2)
            TextField("For example: do it without new dependencies", text: $note, axis: .vertical)
                .font(.body)
                .lineLimit(2, reservesSpace: true)
                .focused($isNoteFocused)
                .tint(.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.chatPage, in: .rect(cornerRadius: 14, style: .continuous))
        }
        HStack(spacing: 10) {
            Button {
                isNoteFocused = false
                withAnimation(.smooth(duration: 0.35)) { isRefining = false }
            } label: {
                Text("Cancel")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.surfaceRaised, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            Button {
                model.answer(request, SessionModel.revision(note))
            } label: {
                Text("Send")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
    }
}
