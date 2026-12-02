@testable import AeonCore
import Foundation

// The parser the apps had before the timeline, frozen as it was: the oracle the Mac's records are
// held to (`TimelineParityTests`). It reads Claude Code's transcript lines as the Mac sent them
// then. Its texts are the English the apps showed.

/// Turns Claude Code's JSONL transcript entries into chat pieces, skipping
/// bookkeeping entries, meta messages, system reminders and subagent chatter. What Claude Code
/// itself puts in the user's turn (a background task ending, another session's message) is a
/// quiet line, not your message.
enum LegacyTranscriptParser {
    static func pieces(of entry: JSONValue) -> [LegacyPiece] {
        guard let type = entry["type"]?.string,
              entry["isSidechain"]?.bool != true,
              entry["isMeta"]?.bool != true,
              // The summary a compaction leaves for Claude: "Context compacted" says it.
              entry["isCompactSummary"]?.bool != true
        else { return [] }

        switch type {
        case "user":
            // Who put it in the turn: you (`human`, or the phone through the mod), or Claude Code.
            switch entry["origin"]?["kind"]?.string {
            case "task-notification":
                return taskPieces(text(of: entry["message"]?["content"]))
            case "peer":
                return [.notice(peerNotice(entry["origin"]))]
            default:
                return userPieces(entry["message"]?["content"], result: entry["toolUseResult"])
            }
        case "assistant":
            if isNoResponse(entry["message"]) { return [] }
            return assistantPieces(entry["message"]?["content"])
        case "system" where entry["subtype"]?.string == "compact_boundary":
            return [.notice("Context compacted")]
        case "attachment" where entry["attachment"]?["type"]?.string == "queued_command":
            return queuedPieces(entry["attachment"])
        default:
            return []
        }
    }

    static func date(of entry: JSONValue) -> Date? {
        guard let stamp = entry["timestamp"]?.string else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(stamp)
    }

    /// - Parameter result: the line's `toolUseResult`, which tells of its one tool result: for an
    ///   edit, its hunks.
    private static func userPieces(_ content: JSONValue?, result: JSONValue?) -> [LegacyPiece] {
        switch content {
        case .string(let text):
            if text.hasPrefix("[Request interrupted") { return [.notice("Interrupted")] }
            // Older transcripts don't say where a turn came from.
            if isTaskNotification(text) { return taskPieces(text) }
            if isCommandOutput(text) { return commandOutput(text).map { [.notice($0)] } ?? [] }
            return visibleText(text).map { [.userText($0)] } ?? []
        case .array(let blocks):
            let results = blocks.filter { $0["type"]?.string == "tool_result" }.count
            let hunks = results == 1 ? result?["structuredPatch"].flatMap(LegacyMeaning.hunks(patch:)) : nil
            var pieces: [LegacyPiece] = []
            var texts: [String] = []
            // Numbered as the Mac numbers them to send one: the blocks in order, a tool result's
            // own where the result is.
            var nextPicture = 0
            var pictures: [PicturePlace] = []
            for block in blocks {
                switch block["type"]?.string {
                case "text":
                    if block["text"]?.string?.hasPrefix("[Request interrupted") == true {
                        pieces.append(.notice("Interrupted"))
                    } else if let text = block["text"]?.string, isTaskNotification(text) {
                        pieces += taskPieces(text)
                    } else if let text = block["text"]?.string, isCommandOutput(text) {
                        if let output = commandOutput(text) { pieces.append(.notice(output)) }
                    } else if let text = block["text"]?.string.flatMap(visibleText) {
                        texts.append(text)
                    }
                case "image":
                    pictures.append(picture(block, index: nextPicture))
                    nextPicture += 1
                case "tool_result":
                    let own = block["content"]?.array?.filter { $0["type"]?.string == "image" } ?? []
                    let resultPictures = own.enumerated().map { picture($0.element, index: nextPicture + $0.offset) }
                    nextPicture += own.count
                    if let id = block["tool_use_id"]?.string {
                        pieces.append(.toolResult(
                            toolUseId: id,
                            isError: block["is_error"]?.bool == true,
                            output: resultText(block["content"]),
                            hunks: hunks,
                            pictures: resultPictures
                        ))
                    }
                default:
                    break
                }
            }
            if !texts.isEmpty || !pictures.isEmpty {
                pieces.insert(.userText(texts.joined(separator: "\n\n"), pictures: pictures), at: 0)
            }
            return pieces
        default:
            return []
        }
    }

    /// A picture block's place, with the size the Mac left in it when it took the bytes out.
    private static func picture(_ block: JSONValue, index: Int) -> PicturePlace {
        let source = block["source"]
        return PicturePlace(index: index, width: source?["width"]?.number.map(Int.init), height: source?["height"]?.number.map(Int.init))
    }

    private static func assistantPieces(_ content: JSONValue?) -> [LegacyPiece] {
        guard let blocks = content?.array else {
            return content?.string.map { [.assistantText($0)] } ?? []
        }
        return blocks.compactMap { block in
            switch block["type"]?.string {
            case "text":
                guard let text = block["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                return .assistantText(text)
            case "tool_use":
                guard let id = block["id"]?.string, let name = block["name"]?.string else { return nil }
                return .toolUse(id: id, name: name, input: block["input"] ?? .null)
            case "thinking":
                return .thinking(block["thinking"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            case "redacted_thinking":
                return .thinking("")
            default:
                return nil
            }
        }
    }

    /// The reply Claude Code writes itself for a turn that was stopped, as it takes the next
    /// message: nobody said it. Its other replies of its own (an API's error, a limit reached)
    /// tell why a turn ended and stay.
    private static func isNoResponse(_ message: JSONValue?) -> Bool {
        message?["model"]?.string == "<synthetic>" && text(of: message?["content"]) == "No response requested."
    }

    /// Wrappers Claude Code adds around user turns that nobody typed.
    private static let hiddenPrefixes = [
        "<system-reminder", "<command-", "<local-command-", "<user-memory-input", "<bash-", "Caveat: The messages below",
    ]

    /// Text a person typed; `nil` for wrappers such as `<system-reminder>`. A slash command shows
    /// as it was typed. What was pasted shows without the `<pasted_content>` marks around it.
    private static func visibleText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<command-"), let command = commandLine(trimmed) { return command }
        guard !trimmed.isEmpty, !hiddenPrefixes.contains(where: trimmed.hasPrefix) else { return nil }
        guard trimmed.contains("<pasted_content") else { return trimmed }
        let unwrapped = trimmed.replacing(/<\/?pasted_content[^>]*>/, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return unwrapped.isEmpty ? nil : unwrapped
    }

    /// What reached Claude while it worked, joined to the turn rather than a turn of its own: your
    /// message, a background task ending, another session's message.
    private static func queuedPieces(_ queued: JSONValue?) -> [LegacyPiece] {
        let prompt = queued?["prompt"]
        if queued?["commandMode"]?.string == "task-notification" || queued?["origin"]?["kind"]?.string == "task-notification" {
            return taskPieces(text(of: prompt))
        }
        if queued?["origin"]?["kind"]?.string == "peer" {
            return [.notice(peerNotice(queued?["origin"]))]
        }
        // `bash` and other modes are commands of the Mac's own, not words to Claude.
        guard queued?["commandMode"]?.string ?? "prompt" == "prompt" else { return [] }
        return userPieces(prompt, result: nil)
    }

    /// `Report from agent “general-purpose”`, or another session's message.
    private static func peerNotice(_ origin: JSONValue?) -> String {
        origin?["name"]?.string.map { "Report from agent “\($0)”" } ?? "Message from another session"
    }

    /// A slash command as it was typed, `/review 12`, from what Claude Code records of it:
    /// `<command-name>/review</command-name>`, its `<command-args>` and its `<command-message>`.
    private static func commandLine(_ text: String) -> String? {
        guard let name = tag("command-name", in: text), !name.isEmpty else { return nil }
        let line = name.hasPrefix("/") ? name : "/\(name)"
        guard let args = tag("command-args", in: text), !args.isEmpty else { return line }
        return "\(line) \(args)"
    }

    /// What a command of Claude Code's own printed: `<local-command-stdout>`.
    private static func isCommandOutput(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<local-command-stdout>") || trimmed.hasPrefix("<local-command-stderr>")
    }

    /// That output as a quiet line (`Set model to claude-opus-5-5`), without the terminal's colors
    /// and code marks. None when it is empty, or for a compaction, which has a line of its own.
    private static func commandOutput(_ text: String) -> String? {
        let output = tag("local-command-stdout", in: text) ?? tag("local-command-stderr", in: text) ?? ""
        let plain = output
            .replacing(/\u{1B}\[[0-9;]*[A-Za-z]/, with: "")
            .replacing("`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty, !plain.hasPrefix("Compacted") else { return nil }
        return plain
    }

    private static func isTaskNotification(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification")
    }

    /// A background task's end: the line in the chat, and the end of the task the call started.
    private static func taskPieces(_ text: String) -> [LegacyPiece] {
        var pieces: [LegacyPiece] = [.notice(taskNotice(text))]
        if let toolUseId = tag("tool-use-id", in: text) {
            // `Background command "Build" failed (exit code 2)`
            let exitCode = tag("summary", in: text)
                .flatMap { $0.firstMatch(of: /exit code (\d+)/) }
                .flatMap { Int($0.1) }
            pieces.append(.taskEnded(toolUseId: toolUseId, status: tag("status", in: text)?.lowercased() ?? "completed", exitCode: exitCode))
        }
        return pieces
    }

    /// What `<name>…</name>` holds in a notification.
    private static func tag(_ name: String, in text: String) -> String? {
        guard let start = text.range(of: "<\(name)>"), let end = text.range(of: "</\(name)>", range: start.upperBound..<text.endIndex)
        else { return nil }
        return String(text[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `Background task “Build InAppStore” finished`, from the notification's summary and status.
    static func taskNotice(_ text: String) -> String {
        func tag(_ name: String) -> String? { Self.tag(name, in: text) }
        // `Background command "Wait for the build" completed (exit code 0)`: what is quoted is its name.
        let summary = tag("summary") ?? ""
        let parts = summary.split(separator: "\"", omittingEmptySubsequences: false)
        let name = parts.count >= 3 ? String(parts[1]) : nil
        switch tag("status")?.lowercased() {
        case "failed", "error":
            return name.map { "Background task “\($0)” failed" } ?? "Background task failed"
        case "killed", "stopped", "cancelled", "canceled":
            return name.map { "Background task “\($0)” stopped" } ?? "Background task stopped"
        default:
            return name.map { "Background task “\($0)” finished" } ?? "Background task finished"
        }
    }

    /// The text of a turn, whether it is one string or text blocks.
    private static func text(of content: JSONValue?) -> String {
        switch content {
        case .string(let text): text
        case .array(let blocks): blocks.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }.joined(separator: "\n")
        default: ""
        }
    }

    private static func resultText(_ content: JSONValue?) -> String {
        switch content {
        case .string(let text):
            text
        case .array(let blocks):
            blocks.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }.joined(separator: "\n")
        default:
            ""
        }
    }
}
