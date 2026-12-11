import Foundation
import NaturalLanguage
import Observation
import Translation

/// On-device translation of Claude's and other agents' thinking into the device's language using
/// Apple's Translation framework. Translation happens locally when enabled; code blocks, inline
/// code, and URLs are kept verbatim, and every thought can be switched back to its original.
@MainActor @Observable
final class ThoughtTranslation {
    static let shared = ThoughtTranslation()
    static let enabledKey = "chat.translateThoughts"

    private static let cacheLimit = 400

    private struct CacheKey: Hashable {
        let target: String
        let text: String
    }

    private enum EngineResult: Sendable {
        case translated(String)
        case needsDownload(Locale.Language)
        case skipped
        case unavailable
    }

    /// Whether thought translation is turned on in Settings.
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if !isEnabled {
                neededSource = nil
            }
            revision += 1
        }
    }

    /// Bumped whenever the setting toggles or a language pack finishes installing, so open chats
    /// refresh their translations.
    private(set) var revision = 0

    /// The source language of a thought that could not be translated yet because its pack is not
    /// installed on the device.
    private(set) var neededSource: Locale.Language?

    @ObservationIgnored private var cache: [CacheKey: String] = [:]
    @ObservationIgnored private var cacheOrder: [CacheKey] = []
    @ObservationIgnored private var inFlight: [CacheKey: Task<String?, Never>] = [:]

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    /// The user's preferred language, matching the app's UI language.
    static var targetLanguage: Locale.Language {
        Locale.preferredLanguages.first.map(Locale.Language.init(identifier:)) ?? Locale.current.language
    }

    /// Whether `a` and `b` represent the same language and script, ignoring region differences such
    /// as `en-US` vs `en-GB` while keeping `zh-Hans` distinct from `zh-Hant`.
    nonisolated static func sameLanguage(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        let left = Locale.Language(identifier: a.maximalIdentifier)
        let right = Locale.Language(identifier: b.maximalIdentifier)
        guard left.languageCode?.identifier == right.languageCode?.identifier else { return false }
        return left.script?.identifier == right.script?.identifier
    }

    /// Whether Apple Translation supports translating into `target` on this device.
    nonisolated static func isTargetSupported(_ target: Locale.Language) async -> Bool {
        let supported = await LanguageAvailability().supportedLanguages
        return supported.contains { sameLanguage($0, target) }
    }

    /// Returns a cached translation synchronously if available and enabled.
    func cached(_ text: String) -> String? {
        guard isEnabled else { return nil }
        return cache[CacheKey(target: Self.targetLanguage.maximalIdentifier, text: text)]
    }

    /// Translates `text` into the user's language on device, returning `nil` if disabled, already
    /// in the target language, or waiting on a language pack download.
    func translate(_ text: String) async -> String? {
        guard isEnabled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let target = Self.targetLanguage
        let key = CacheKey(target: target.maximalIdentifier, text: text)
        if let hit = cache[key] { return hit }
        if let task = inFlight[key] { return await task.value }

        let task = Task<String?, Never> {
            let outcome = await Self.translateText(text, to: target)
            return handle(outcome, key: key)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    /// Marks a missing language pack as installed so open sessions retry translating thoughts.
    func markLanguageInstalled() {
        neededSource = nil
        revision += 1
    }

    private func handle(_ outcome: EngineResult, key: CacheKey) -> String? {
        switch outcome {
        case .translated(let result):
            store(result, for: key)
            return result
        case .needsDownload(let source):
            if neededSource == nil { neededSource = source }
            return nil
        case .skipped, .unavailable:
            return nil
        }
    }

    private func store(_ translation: String, for key: CacheKey) {
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > Self.cacheLimit {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
        cache[key] = translation
    }

    /// Runs language identification, availability checks, and on-device translation off the main
    /// actor, keeping `TranslationSession` strictly local so non-Sendable types never cross actors.
    nonisolated private static func translateText(_ text: String, to target: Locale.Language) async -> EngineResult {
        let pieces = ThoughtMarkdown.split(text)
        let sample = pieces.compactMap { piece -> String? in
            guard case .translatable(_, let body) = piece else { return nil }
            return ThoughtMarkdown.naturalText(in: body)
        }.joined(separator: " ")

        guard let source = detectLanguage(in: sample), !sameLanguage(source, target) else {
            return .skipped
        }

        let availability = LanguageAvailability()
        let status = await availability.status(from: source, to: target)
        switch status {
        case .installed:
            break
        case .supported:
            return .needsDownload(source)
        case .unsupported:
            return .unavailable
        @unknown default:
            return .unavailable
        }

        let session = TranslationSession(installedSource: source, target: target)
        var bodies: [(index: Int, body: String)] = []
        for (index, piece) in pieces.enumerated() {
            if case .translatable(_, let body) = piece,
               ThoughtMarkdown.naturalText(in: body).contains(where: \.isLetter) {
                bodies.append((index, body))
            }
        }
        guard !bodies.isEmpty else { return .skipped }

        do {
            let translated = try await translateSegments(bodies, using: session)
            var rebuilt: [String] = []
            rebuilt.reserveCapacity(pieces.count)
            for (index, piece) in pieces.enumerated() {
                switch piece {
                case .verbatim(let raw):
                    rebuilt.append(raw)
                case .translatable(let prefix, let body):
                    rebuilt.append(prefix + (translated[index] ?? body))
                }
            }
            let output = rebuilt.joined(separator: "\n")
            if output.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) {
                return .skipped
            }
            return .translated(output)
        } catch TranslationError.notInstalled {
            return .needsDownload(source)
        } catch {
            return .unavailable
        }
    }

    nonisolated private static func translateSegments(
        _ segments: [(index: Int, body: String)],
        using session: TranslationSession
    ) async throws -> [Int: String] {
        var result: [Int: String] = [:]
        if #available(iOS 26.4, macOS 26.4, *) {
            let requests = segments.map { segment in
                TranslationSession.Request(
                    sourceText: ThoughtMarkdown.attributedForTranslation(segment.body),
                    clientIdentifier: String(segment.index)
                )
            }
            let responses = try await session.translations(from: requests)
            for response in responses {
                guard let id = response.clientIdentifier.flatMap(Int.init) else { continue }
                let text = response.attributedTargetText.map { String($0.characters) } ?? response.targetText
                result[id] = text
            }
        } else {
            var placeholdersByIndex: [Int: [String]] = [:]
            var rawByIndex: [Int: String] = [:]
            let requests = segments.map { segment in
                let masked = ThoughtMarkdown.maskProtected(segment.body)
                placeholdersByIndex[segment.index] = masked.tokens
                rawByIndex[segment.index] = segment.body
                return TranslationSession.Request(sourceText: masked.text, clientIdentifier: String(segment.index))
            }
            let responses = try await session.translations(from: requests)
            for response in responses {
                guard let id = response.clientIdentifier.flatMap(Int.init) else { continue }
                let tokens = placeholdersByIndex[id] ?? []
                if let restored = ThoughtMarkdown.restoreProtected(response.targetText, tokens: tokens) {
                    result[id] = restored
                } else if let raw = rawByIndex[id], let fallback = try? await session.translate(raw).targetText {
                    result[id] = fallback
                }
            }
        }
        return result
    }

    nonisolated private static func detectLanguage(in sample: String) -> Locale.Language? {
        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(where: \.isLetter) else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        if let dominant = recognizer.dominantLanguage, dominant != .undetermined {
            return Locale.Language(identifier: dominant.rawValue)
        }
        if let best = recognizer.languageHypotheses(withMaximum: 1).first,
           best.key != .undetermined, best.value >= 0.5 {
            return Locale.Language(identifier: best.key.rawValue)
        }
        return nil
    }
}

/// Splits Markdown thoughts into verbatim code/table lines and translatable prose segments, while
/// keeping inline code spans and URLs intact.
enum ThoughtMarkdown {
    enum Piece: Equatable {
        case verbatim(String)
        case translatable(prefix: String, body: String)
    }

    /// Splits `markdown` into preserved blocks (fenced code, tables, rules, blank lines) and
    /// translatable prose lines/paragraphs with their leading Markdown prefix intact.
    nonisolated static func split(_ markdown: String) -> [Piece] {
        var pieces: [Piece] = []
        var paragraph: [String] = []
        var inCodeFence = false

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            pieces.append(.translatable(prefix: "", body: paragraph.joined(separator: " ")))
            paragraph = []
        }

        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushParagraph()
                inCodeFence.toggle()
                pieces.append(.verbatim(rawLine))
                continue
            }
            if inCodeFence {
                pieces.append(.verbatim(rawLine))
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("|") || trimmed == "---" || trimmed == "***" {
                flushParagraph()
                pieces.append(.verbatim(rawLine))
                continue
            }
            if let (prefix, body) = structuredPrefix(of: rawLine) {
                flushParagraph()
                pieces.append(.translatable(prefix: prefix, body: body))
            } else {
                paragraph.append(trimmed)
            }
        }
        flushParagraph()
        return pieces
    }

    /// Returns the prose portion of `text` with inline code and URLs removed, for language
    /// detection and letter checks.
    nonisolated static func naturalText(in text: String) -> String {
        let ranges = protectedRanges(in: text)
        guard !ranges.isEmpty else { return text }
        var output = ""
        var cursor = text.startIndex
        for range in ranges {
            output.append(contentsOf: text[cursor..<range.lowerBound])
            output.append(" ")
            cursor = range.upperBound
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return output
    }

    /// Marks inline code spans and URLs with `skipsTranslation` so Apple Translation leaves them
    /// verbatim inside the translated sentence.
    @available(iOS 26.4, macOS 26.4, *)
    nonisolated static func attributedForTranslation(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        for range in protectedRanges(in: text) {
            if let lower = AttributedString.Index(range.lowerBound, within: attributed),
               let upper = AttributedString.Index(range.upperBound, within: attributed) {
                attributed[lower..<upper].skipsTranslation = true
            }
        }
        return attributed
    }

    /// Replaces inline code spans and URLs with numbered tokens for OS releases prior to 26.4.
    nonisolated static func maskProtected(_ text: String) -> (text: String, tokens: [String]) {
        let ranges = protectedRanges(in: text)
        guard !ranges.isEmpty else { return (text, []) }
        var output = ""
        var tokens: [String] = []
        var cursor = text.startIndex
        for range in ranges {
            output.append(contentsOf: text[cursor..<range.lowerBound])
            output.append("⟦\(tokens.count)⟧")
            tokens.append(String(text[range]))
            cursor = range.upperBound
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return (output, tokens)
    }

    /// Restores numbered tokens after translation, returning `nil` if any token was dropped or
    /// altered by the translator.
    nonisolated static func restoreProtected(_ text: String, tokens: [String]) -> String? {
        guard !tokens.isEmpty else { return text }
        var restored = text
        for (index, token) in tokens.enumerated() {
            let marker = "⟦\(index)⟧"
            guard restored.contains(marker) else { return nil }
            restored = restored.replacingOccurrences(of: marker, with: token)
        }
        return restored
    }

    /// Extracts `(prefix, body)` for headings, list items, and blockquotes so their Markdown
    /// markers remain untouched.
    nonisolated private static func structuredPrefix(of line: String) -> (String, String)? {
        let indentCount = line.prefix { $0 == " " || $0 == "\t" }.count
        let indent = String(line.prefix(indentCount))
        let rest = line.dropFirst(indentCount)

        let hashes = rest.prefix { $0 == "#" }.count
        if (1...6).contains(hashes), rest.dropFirst(hashes).first == " " {
            let split = rest.index(rest.startIndex, offsetBy: hashes + 1)
            return (indent + String(rest[..<split]), String(rest[split...]))
        }
        if rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("> ") {
            let split = rest.index(rest.startIndex, offsetBy: 2)
            return (indent + String(rest[..<split]), String(rest[split...]))
        }
        let digits = rest.prefix { $0.isNumber }.count
        if digits > 0, rest.dropFirst(digits).hasPrefix(". ") {
            let split = rest.index(rest.startIndex, offsetBy: digits + 2)
            return (indent + String(rest[..<split]), String(rest[split...]))
        }
        return nil
    }

    /// Finds non-overlapping ranges of inline code spans (`` `...` ``) and bare URLs in `text`.
    nonisolated private static func protectedRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var index = text.startIndex

        while index < text.endIndex {
            if text[index] == "`" {
                var tickEnd = index
                while tickEnd < text.endIndex, text[tickEnd] == "`" {
                    tickEnd = text.index(after: tickEnd)
                }
                let tickCount = text.distance(from: index, to: tickEnd)
                let delimiter = String(repeating: "`", count: tickCount)
                if let closing = text.range(of: delimiter, range: tickEnd..<text.endIndex) {
                    ranges.append(index..<closing.upperBound)
                    index = closing.upperBound
                    continue
                }
                index = tickEnd
            } else {
                index = text.index(after: index)
            }
        }

        if let urlRegex = try? Regex(#"https?://[^\s)>\]]+"#) {
            for match in text.matches(of: urlRegex) {
                let candidate = match.range
                if !ranges.contains(where: { $0.overlaps(candidate) }) {
                    ranges.append(candidate)
                }
            }
        }

        return ranges.sorted { $0.lowerBound < $1.lowerBound }
    }
}
