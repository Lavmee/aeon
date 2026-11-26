import CCRemoteCore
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
        (.standard, "Разрешение на каждую правку"),
        (.acceptEdits, "Команды — по-прежнему с вопросом"),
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
                Text("Начать по плану?")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                if onMac {
                    Text("Начать можно только на \(model.hostWord)")
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                } else if model.turnChanges() == nil {
                    Text("Claude пока ничего не менял")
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
                Text("Доработать")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.surfaceRaised, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            Button {
                if onMac {
                    model.passToMac(request)
                } else {
                    model.answer(request, allow: true, mode: mode)
                }
            } label: {
                Text(onMac ? "Решить на \(model.hostWord)" : "Начать")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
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
                Text("Режим")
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
        .accessibilityLabel("Режим после плана")
        .accessibilityValue(mode.title)
    }

    @ViewBuilder
    private var refining: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Что поменять в плане?")
                .font(.body.weight(.semibold))
                .foregroundStyle(.ink)
                .padding(.horizontal, 2)
            TextField("Например: сделай без новых зависимостей", text: $note, axis: .vertical)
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
                Text("Отмена")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.surfaceRaised, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            Button {
                model.answer(request, allow: false, note: note)
            } label: {
                Text("Отправить")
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
