#if !AEON_CHAT_SDK
import SwiftUI
import UIKit

/// Claude's answer in the open chat: paragraphs with inline Markdown (bold, code, links) and fenced
/// code blocks in a box of their own that scrolls sideways. Headings, lists and tables stay as their
/// characters: their lines and spacing are kept, which reads well enough.
struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.blocks(of: text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let prose):
                    Text(Self.inline(prose))
                        .textSelection(.enabled)
                case .code(let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(12)
                    }
                    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    enum Block: Equatable {
        case prose(String)
        case code(String)
    }

    /// The text cut at its ``` fences: prose and code by turns, empty pieces left out. A fence left
    /// open runs to the end, as Claude's answer may still be coming.
    static func blocks(of text: String) -> [Block] {
        var blocks: [Block] = []
        var lines: [Substring] = []
        var inCode = false
        func flush() {
            let piece = lines.joined(separator: "\n")
            if inCode {
                if !piece.isEmpty { blocks.append(.code(piece)) }
            } else {
                let prose = piece.trimmingCharacters(in: .newlines)
                if !prose.isEmpty { blocks.append(.prose(prose)) }
            }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                inCode.toggle()
            } else {
                lines.append(line)
            }
        }
        flush()
        return blocks
    }

    static func inline(_ prose: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: prose, options: options)) ?? AttributedString(prose)
    }
}
#endif
