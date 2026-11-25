import CCRemoteCore
import SwiftUI

/// Claude's plan, in the chat: its steps, numbered, the files it will touch, and the whole of it
/// a tap away. Whether to start is asked over the field.
struct PlanCard: View {
    @Environment(SessionModel.self) private var model
    let call: ToolCall
    let plan: String

    /// More steps than this read as a list to open, not a card.
    private static let shownSteps = 6

    var body: some View {
        let outline = PlanOutline(plan)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.inkSecondary)
                        .accessibilityHidden(true)
                    Text("План")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.ink)
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !outline.steps.isEmpty {
                        Text("\(outline.steps.count) \(Russian.plural(outline.steps.count, "шаг", "шага", "шагов"))")
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                    }
                }
                if outline.steps.isEmpty {
                    Text(outline.summary)
                        .font(.subheadline)
                        .foregroundStyle(.ink)
                        .lineLimit(5)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(outline.steps.prefix(Self.shownSteps).enumerated()), id: \.offset) { index, step in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(index + 1).")
                                    .foregroundStyle(.inkSecondary)
                                    .monospacedDigit()
                                    .frame(minWidth: 18, alignment: .leading)
                                Text(step)
                                    .foregroundStyle(.ink)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.subheadline)
                            .accessibilityElement(children: .combine)
                        }
                        if outline.steps.count > Self.shownSteps {
                            let more = outline.steps.count - Self.shownSteps
                            Text("…и ещё \(more) \(Russian.plural(more, "шаг", "шага", "шагов"))")
                                .font(.footnote)
                                .foregroundStyle(.inkSecondary)
                        }
                    }
                }
                if let files = outline.filesLine {
                    Text(files)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                }
            }
            .padding(.horizontal, 16)
            VStack(spacing: 0) {
                Divider()
                Button {
                    model.showPlan(toolUseId: call.toolUseId)
                } label: {
                    HStack {
                        Text("План целиком")
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.accent)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The plan in full: its Markdown, set as text.
struct PlanSheet: View {
    let plan: ShownPlan
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                MarkdownBlocks(markdown: plan.text)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .navigationTitle("План")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Готово")
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.accentFill)
                }
            }
        }
        .presentationDragIndicator(.visible)
    }
}

/// Markdown as the plan uses it: headings, lists, code and tables, paragraphs, and inline marks.
struct MarkdownBlocks: View {
    let markdown: String

    private enum Block: Hashable {
        case heading(level: Int, text: String)
        case item(marker: String, indent: Int, text: String)
        case code(String)
        case table(String)
        case paragraph(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(_ block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(level == 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.weight(.semibold))
                .foregroundStyle(.ink)
                .padding(.top, level <= 2 ? 8 : 2)
                .accessibilityAddTraits(.isHeader)
        case .item(let marker, let indent, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .foregroundStyle(.inkSecondary)
                    .monospacedDigit()
                Text(Self.inline(text))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.body)
            .padding(.leading, CGFloat(indent) * 18)
        case .code(let code), .table(let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.ink)
                    .padding(12)
            }
            .background(.surface, in: .rect(cornerRadius: 12, style: .continuous))
        case .paragraph(let text):
            Text(Self.inline(text))
                .font(.body)
                .foregroundStyle(.ink)
        }
    }

    private var blocks: [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]?
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }
        for line in markdown.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if let lines = code {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    flush()
                    code = []
                }
                continue
            }
            if code != nil {
                code?.append(line)
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = (line.prefix { $0 == " " }.count) / 2
            if trimmed.isEmpty {
                flush()
            } else if let hashes = Optional(trimmed.prefix { $0 == "#" }.count), (1...6).contains(hashes),
                      trimmed.dropFirst(hashes).first == " " {
                flush()
                blocks.append(.heading(level: hashes, text: String(trimmed.dropFirst(hashes + 1))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flush()
                blocks.append(.item(marker: "•", indent: indent, text: String(trimmed.dropFirst(2))))
            } else if let digits = Optional(trimmed.prefix { $0.isNumber }), !digits.isEmpty,
                      trimmed.dropFirst(digits.count).hasPrefix(". ") {
                flush()
                blocks.append(.item(marker: "\(digits).", indent: indent, text: String(trimmed.dropFirst(digits.count + 2))))
            } else if trimmed.hasPrefix("|") {
                // Tables as they are written: monospaced, a row a line.
                flush()
                if trimmed.allSatisfy({ "|-: ".contains($0) }) { continue }
                if case .table(let rows) = blocks.last {
                    blocks[blocks.count - 1] = .table(rows + "\n" + trimmed)
                } else {
                    blocks.append(.table(trimmed))
                }
            } else if trimmed == "---" || trimmed == "***" {
                flush()
            } else {
                paragraph.append(trimmed)
            }
        }
        flush()
        if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
        return blocks
    }

    private static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
