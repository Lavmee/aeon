import Foundation

/// A plan Claude wrote, in Markdown, as a card tells it: its steps, a few words when it has no
/// list, and the files it names.
struct PlanOutline: Hashable, Sendable {
    let steps: [String]
    /// The first paragraph, for a plan without steps.
    let summary: String
    /// The files the plan names, by name.
    let files: [String]

    init(_ markdown: String) {
        let lines = markdown.components(separatedBy: .newlines)
        steps = Self.steps(in: lines)
        summary = Self.summary(in: lines)
        files = Self.files(in: markdown)
    }

    /// `Will touch ComposerView.swift, Info.plist and SpeechInput.swift`. The files past three
    /// are counted on their own, as a plural, and take the last one's place in the sentence.
    var filesLine: String? {
        guard !files.isEmpty else { return nil }
        let shown = Array(files.prefix(3))
        if files.count > shown.count {
            let more = files.count - shown.count
            let rest = String(localized: "\(more) more files")
            return String(localized: "Will touch \(shown.joined(separator: ", ")) and \(rest)")
        }
        guard shown.count > 1, let last = shown.last else { return String(localized: "Will touch \(shown[0])") }
        return String(localized: "Will touch \(shown.dropLast().joined(separator: ", ")) and \(last)")
    }

    // MARK: Reading the Markdown

    private struct Section {
        let heading: String
        var numbered: [String] = []
        var bullets: [String] = []
    }

    /// Sections about what to do, whose list is the plan's steps.
    private static let stepWords = ["шаг", "этап", "план", "порядок", "реализац", "что сделать", "что делаем", "изменени",
                                    "step", "plan", "implementation", "approach", "change", "task"]
    /// Sections about something else.
    private static let asideWords = ["контекст", "context", "провер", "verification", "test", "тест", "риск", "risk",
                                     "исследован", "вне ", "out of scope", "вопрос", "question", "заметк", "note"]

    private static func steps(in lines: [String]) -> [String] {
        var sections: [Section] = [Section(heading: "")]
        var headings: [String] = []
        var inCode = false
        for line in lines {
            if line.hasPrefix("```") { inCode.toggle(); continue }
            guard !inCode else { continue }
            if let title = heading(line) {
                sections.append(Section(heading: title.text.lowercased()))
                if title.level >= 2 { headings.append(title.text) }
                continue
            }
            // Top-level items only: nested ones are details of a step.
            if let item = numberedItem(line) {
                sections[sections.count - 1].numbered.append(item)
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                sections[sections.count - 1].bullets.append(inline(String(line.dropFirst(2))))
            }
        }
        let doing = sections.filter { section in stepWords.contains { section.heading.contains($0) } }
        // Headings numbered `1.` or lettered `A.` are the steps, under whatever names their part.
        let counted = headings.compactMap(Self.unnumbered)
        let found: [String]
        if counted.count >= 2 {
            found = counted
        } else if let section = doing.first(where: { $0.numbered.count >= 2 }) {
            found = section.numbered
        } else if let section = sections.first(where: { $0.numbered.count >= 2 && !isAside($0.heading) }) {
            found = section.numbered
        } else if case let parts = headings.filter({ !isAside($0.lowercased()) }), parts.count >= 2 {
            found = parts
        } else if let section = doing.first(where: { $0.bullets.count >= 2 }) {
            found = section.bullets
        } else {
            found = []
        }
        return found.map(Self.short)
    }

    /// `1. Shared logic` or `A. What's new` without its number; `nil` for a heading without one.
    private static func unnumbered(_ heading: String) -> String? {
        let mark = heading.prefix { $0.isNumber || ($0.isUppercase && $0.isLetter && $0.isASCII) }
        guard !mark.isEmpty, mark.count <= 2, mark.allSatisfy(\.isNumber) || mark.count == 1 else { return nil }
        let rest = heading.dropFirst(mark.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return String(rest.dropFirst(2))
    }

    /// A step as a card says it: its first sentence, before a dash's details, without a colon.
    private static func short(_ step: String) -> String {
        var text = step
        if let dash = text.range(of: " — "), text.distance(from: text.startIndex, to: dash.lowerBound) >= 8 {
            text = String(text[..<dash.lowerBound])
        }
        if let stop = text.range(of: ". "), text.distance(from: text.startIndex, to: stop.lowerBound) >= 12 {
            text = String(text[..<stop.lowerBound])
        }
        // A line cut mid-parenthesis: without it.
        if let open = text.range(of: " (", options: .backwards), !text[open.upperBound...].contains(")") {
            text = String(text[..<open.lowerBound])
        }
        while let last = text.last, ":.;".contains(last) { text.removeLast() }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func isAside(_ heading: String) -> Bool {
        asideWords.contains { heading.contains($0) }
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...4).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return (hashes, inline(String(line.dropFirst(hashes + 1))))
    }

    private static func numberedItem(_ line: String) -> String? {
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        let text = inline(String(rest.dropFirst(2)))
        return text.isEmpty ? nil : text
    }

    private static func summary(in lines: [String]) -> String {
        var paragraph: [String] = []
        var inCode = false
        for line in lines {
            if line.hasPrefix("```") { inCode.toggle(); continue }
            guard !inCode else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || heading(line) != nil {
                if !paragraph.isEmpty { break }
                continue
            }
            paragraph.append(inline(trimmed))
        }
        return paragraph.joined(separator: " ")
    }

    private static func files(in markdown: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for part in markdown.components(separatedBy: "`").enumerated() where part.offset % 2 == 1 {
            // `Auth.kt:202-222` names Auth.kt.
            let token = part.element.split(separator: ":").first.map(String.init) ?? ""
            guard !token.contains(" "), !token.contains("("), !token.contains("*"), let name = token.split(separator: "/").last.map(String.init),
                  let dot = name.lastIndex(of: "."), dot != name.startIndex
            else { continue }
            let ext = name[name.index(after: dot)...]
            guard fileExtensions.contains(String(ext)), seen.insert(name).inserted else { continue }
            out.append(name)
        }
        return out
    }

    /// What a file's name ends in: `human.email` or `users.id` are not files.
    private static let fileExtensions: Set<String> = [
        "swift", "kt", "kts", "java", "rs", "ts", "tsx", "js", "jsx", "mjs", "py", "go", "rb", "md", "json", "yaml", "yml",
        "toml", "plist", "xml", "html", "css", "scss", "sql", "sh", "gradle", "h", "m", "mm", "c", "cc", "cpp", "hpp", "cs",
        "php", "txt", "lock", "proto", "graphql", "storyboard", "xib", "xcconfig", "entitlements", "strings", "dart", "vue",
        "svelte", "ex", "exs", "ini", "conf", "cfg", "csv", "pbxproj", "xcstrings", "env",
    ]

    /// Markdown's marks out of a line: `**`, backticks, links.
    static func inline(_ text: String) -> String {
        var text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        // [words](link) → words
        while let open = text.range(of: "]("), let close = text[open.upperBound...].firstIndex(of: ")"),
              let start = text[..<open.lowerBound].lastIndex(of: "[") {
            let words = text[text.index(after: start)..<open.lowerBound]
            text.replaceSubrange(start...close, with: words)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}
