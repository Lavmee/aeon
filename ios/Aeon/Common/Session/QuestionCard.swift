import AeonCore
import SwiftUI

/// Claude's questions in place of the field, one at a time: the choices it offers, an answer of
/// your own, and "Skip". The answers go back as the tool's input, as the Mac's dialog sends
/// them.
struct QuestionCard: View {
    @Environment(SessionModel.self) private var model
    let request: PermissionRequest
    @State private var index = 0
    /// The choices picked, by question.
    @State private var picks: [Int: Set<Int>] = [:]
    /// Answers of the person's own, by question, and the questions where one is picked.
    @State private var own: [Int: String] = [:]
    @State private var ownPicked: Set<Int> = []
    @State private var skipped: Set<Int> = []
    @State private var optionsHeight: CGFloat = 0
    @FocusState private var isOwnFocused: Bool

    /// Taller lists scroll inside the card, so its buttons stay in reach.
    private static let maxOptionsHeight: CGFloat = 300

    private var questions: [AskedQuestion] {
        AskedQuestion.list(in: request.input)
    }

    var body: some View {
        let questions = questions
        let current = min(index, max(questions.count - 1, 0))
        VStack(alignment: .leading, spacing: 12) {
            if questions.indices.contains(current) {
                let question = questions[current]
                header(question, number: current + 1, of: questions.count)
                ScrollView {
                    options(question, at: current)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { optionsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(optionsHeight, Self.maxOptionsHeight))
                .id(current)
                .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                buttons(isLast: current == questions.count - 1, canGo: hasAnswer(current))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 28, style: .continuous))
        .sensoryFeedback(.selection, trigger: picks)
    }

    private func header(_ question: AskedQuestion, number: Int, of count: Int) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "questionmark.bubble")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.waiting)
                .frame(width: 32, height: 32)
                .background(.waitingSoft, in: .rect(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(question.text)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
                if count > 1 {
                    Text("Question \(number) of \(count)")
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                } else if let header = question.header, !header.isEmpty {
                    Text(header)
                        .font(.subheadline)
                        .foregroundStyle(.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func options(_ question: AskedQuestion, at index: Int) -> some View {
        VStack(spacing: 8) {
            ForEach(Array(question.options.enumerated()), id: \.offset) { offset, option in
                let isOn = picks[index]?.contains(offset) == true
                Button {
                    pick(offset, at: index, multi: question.isMulti)
                } label: {
                    HStack(spacing: 12) {
                        Mark(isOn: isOn, isMulti: question.isMulti)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label)
                                .font(.body)
                                .foregroundStyle(.ink)
                            if let note = option.note, !note.isEmpty {
                                Text(note)
                                    .font(.footnote)
                                    .foregroundStyle(.inkSecondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 61)
                    .background(.chatPage, in: .rect(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.accent, lineWidth: 2)
                            .opacity(isOn ? 1 : 0)
                    }
                    .contentShape(.rect(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                // 1, 2, 3 pick an answer on the Mac.
                .macShortcut(KeyEquivalent(Character(String(min(offset + 1, 9)))), modifiers: [])
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .animation(.easeOut(duration: 0.2), value: isOn)
            }
            ownAnswer(at: index, multi: question.isMulti)
        }
    }

    private func ownAnswer(at index: Int, multi: Bool) -> some View {
        let isOn = ownPicked.contains(index)
        return HStack(spacing: 12) {
            Button {
                toggleOwn(at: index, multi: multi)
            } label: {
                Mark(isOn: isOn, isMulti: multi)
                    .frame(width: 32, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Your own answer")
            .accessibilityAddTraits(isOn ? .isSelected : [])
            TextField("Your own answer…", text: Binding(get: { own[index] ?? "" }, set: { own[index] = $0 }), axis: .vertical)
                .font(.body)
                .lineLimit(1...3)
                .tint(.accent)
                .focused($isOwnFocused)
                .onChange(of: isOwnFocused) { _, focused in
                    if focused, !ownPicked.contains(index) { toggleOwn(at: index, multi: multi) }
                }
                .frame(minHeight: 44)
        }
        .padding(.leading, 9)
        .padding(.trailing, 14)
        .frame(minHeight: 52)
        .background(.chatPage, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.accent, lineWidth: 2)
                .opacity(isOn ? 1 : 0)
        }
        .animation(.easeOut(duration: 0.2), value: isOn)
    }

    private func buttons(isLast: Bool, canGo: Bool) -> some View {
        HStack(spacing: 10) {
            Button {
                skip()
            } label: {
                Text("Skip")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.surfaceRaised, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            Button {
                advance()
            } label: {
                (isLast ? Text("Answer") : Text("Next"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .macShortcut(.return)
            .disabled(!canGo)
            .opacity(canGo ? 1 : 0.4)
        }
    }

    // MARK: Answering

    private func pick(_ option: Int, at index: Int, multi: Bool) {
        if multi {
            picks[index, default: []].formSymmetricDifference([option])
        } else {
            picks[index] = [option]
            ownPicked.remove(index)
            isOwnFocused = false
        }
    }

    private func toggleOwn(at index: Int, multi: Bool) {
        if ownPicked.contains(index) {
            ownPicked.remove(index)
            return
        }
        ownPicked.insert(index)
        if !multi { picks[index] = [] }
        isOwnFocused = true
    }

    private func ownText(_ index: Int) -> String? {
        guard ownPicked.contains(index) else { return nil }
        let text = (own[index] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func hasAnswer(_ index: Int) -> Bool {
        !(picks[index] ?? []).isEmpty || ownText(index) != nil
    }

    private func skip() {
        skipped.insert(index)
        picks[index] = []
        ownPicked.remove(index)
        next()
    }

    private func advance() {
        guard hasAnswer(index) else { return }
        skipped.remove(index)
        next()
    }

    private func next() {
        isOwnFocused = false
        if index < questions.count - 1 {
            withAnimation(.smooth(duration: 0.3)) { index += 1 }
        } else {
            finish()
        }
    }

    /// The answers by question, as Claude Code takes them: the labels picked, joined.
    private func finish() {
        let questions = questions
        var answers: [String: JSONValue] = [:]
        for (offset, question) in questions.enumerated() where !skipped.contains(offset) {
            let labels = (picks[offset] ?? []).sorted().compactMap { question.options.indices.contains($0) ? question.options[$0].label : nil }
            let all = labels + [ownText(offset)].compactMap { $0 }
            if !all.isEmpty { answers[question.text] = .string(all.joined(separator: ", ")) }
        }
        guard !answers.isEmpty, case .object(var input) = request.input else {
            model.answer(request, allow: false)
            return
        }
        input["answers"] = .object(answers)
        model.answer(request, allow: true, input: .object(input))
    }
}

/// One of Claude's questions, as `AskUserQuestion` puts it.
private struct AskedQuestion {
    let text: String
    let header: String?
    let options: [(label: String, note: String?)]
    let isMulti: Bool

    /// The questions of the tool's input.
    static func list(in input: JSONValue?) -> [AskedQuestion] {
        (input?["questions"]?.array ?? []).compactMap { item in
            guard let text = item["question"]?.string else { return nil }
            let options = (item["options"]?.array ?? []).compactMap { option -> (String, String?)? in
                guard let label = option["label"]?.string else { return nil }
                return (label, option["description"]?.string)
            }
            return AskedQuestion(text: text, header: item["header"]?.string, options: options, isMulti: item["multiSelect"]?.bool == true)
        }
    }
}

/// A choice's mark: a ring, or a box where several may be picked; filled and ticked when picked.
private struct Mark: View {
    let isOn: Bool
    let isMulti: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isMulti ? 6 : 11, style: .continuous)
        ZStack {
            shape.fill(isOn ? Color.accentFill : Color.clear)
            shape.strokeBorder(isOn ? Color.accentFill : Color.inkSecondary, lineWidth: 1.5)
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .opacity(isOn ? 1 : 0)
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// Claude's questions in the chat: once answered, what you answered, as your own message; while
/// they wait on the Mac, the questions themselves and where to answer them.
struct QuestionAnswersView: View {
    @Environment(SessionModel.self) private var model
    let call: ToolCall

    var body: some View {
        Group {
            if let answers = call.answers, !answers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(answers.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.question)
                                .font(.footnote)
                                .foregroundStyle(.inkSecondary)
                                .lineLimit(3)
                            Text(item.answer ?? String(localized: "No answer"))
                                .textStyle(.bodyLarge)
                                .foregroundStyle(item.answer == nil ? Color.inkSecondary : Color.ink)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
                .frame(maxWidth: 300, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else if call.state == .failed {
                Label("Claude's questions went unanswered", systemImage: "questionmark.bubble")
                    .font(.subheadline)
                    .foregroundStyle(.inkSecondary)
                    .frame(minHeight: 32)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if call.waitsElsewhere {
                AskedElsewhereView(questions: AskedQuestion.list(in: model.transcript.toolInputs[call.toolUseId]),
                                   place: model.desktop == nil ? nil : model.hostWord)
            } else if call.state == .running {
                HStack(spacing: 8) {
                    Circle()
                        .fill(.waiting)
                        .frame(width: 8, height: 8)
                        .frame(width: 15)
                    Text("Waiting for an answer")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.waitingInk)
                }
                .frame(minHeight: 32)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Label("Answer to Claude's question", systemImage: "questionmark.bubble")
                    .font(.subheadline)
                    .foregroundStyle(.inkSecondary)
                    .frame(minHeight: 32)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Claude's questions as they wait on the Mac, to be read here: each with its choices, and under
/// them where to answer; nowhere, once nothing runs the session to take an answer.
private struct AskedElsewhereView: View {
    let questions: [AskedQuestion]
    /// The machine whose Claude waits for the answer.
    let place: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(questions.enumerated()), id: \.offset) { _, question in
                VStack(alignment: .leading, spacing: 6) {
                    Text(question.text)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: question.isMulti ? "square" : "circle")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.inkFaint)
                                .accessibilityHidden(true)
                            Text(option.label)
                                .font(.subheadline)
                                .foregroundStyle(.inkSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                Circle()
                    .fill(place == nil ? Color.inkFaint : Color.waiting)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                (place.map { Text("Answer on \($0)") } ?? Text("No answer"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(place == nil ? Color.inkSecondary : Color.waitingInk)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
