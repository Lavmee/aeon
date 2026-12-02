import AeonCore
import SwiftUI

/// Whether to start on Claude's plan, in place of the field: the mode to go on in, and the plan
/// sent back with what to change. The plan itself is in the chat, over the card. A plan of the
/// Mac's own Claude starts on the Mac alone: leaving plan mode is its card's to do, so here it is
/// sent back or handed to the Mac.
struct PlanDecisionCard: View {
    @Environment(SessionModel.self) private var model
    let request: PermissionRequest
    @State private var mode = PermissionMode.standard
    @State private var isRefining = false
    @State private var note = ""
    @FocusState private var isNoteFocused: Bool

    /// The modes a plan goes on in, and what each means once it is approved.
    private static let modes: [(mode: PermissionMode, meaning: String)] = [
        (.standard, String(localized: "Asks before each edit")),
        (.acceptEdits, String(localized: "Commands still ask first")),
    ]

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
        let onMac = model.isFromMac(request)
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
                    Text("Claude hasn't changed anything yet")
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)

        if !onMac {
            modeMenu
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
                    model.answer(request, .approve(mode: mode.rawValue))
                }
            } label: {
                (onMac ? Text("Decide on \(model.hostWord)") : Text("Start"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .macShortcut(.return)
        }
    }

    /// The mode the plan goes on in.
    private var modeMenu: some View {
        Menu {
            ForEach(Self.modes, id: \.mode) { option in
                Toggle(isOn: Binding(get: { mode == option.mode }, set: { if $0 { mode = option.mode } })) {
                    Text(option.mode.title)
                    Text(option.meaning)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text("Mode")
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(mode.title)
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
        .accessibilityValue(mode.title)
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
