import Foundation
import UniformTypeIdentifiers

/// How a message names the files that go with it: a line of its own each, `[Attached: <path>]`,
/// after what was written. Claude reads each file there on the Mac; the app shows the line as the
/// file. The mod in a session open on the Mac lets it read them without asking.
enum AttachedFiles {
    private static let prefix = "[Attached: "

    /// What was written, then a line for each file.
    static func message(_ text: String, paths: [String]) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = paths.map { "\(prefix)\($0)]" }.joined(separator: "\n")
        return [text, lines].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// What was written, and the files the message names after it.
    static func split(_ message: String) -> (text: String, paths: [String]) {
        var lines = message.components(separatedBy: "\n")
        var paths: [String] = []
        while let last = lines.last {
            let line = last.trimmingCharacters(in: .whitespaces)
            if line.isEmpty, !paths.isEmpty {
                lines.removeLast()
            } else if line.hasPrefix(prefix), line.hasSuffix("]"), line.count > prefix.count + 1 {
                paths.insert(String(line.dropFirst(prefix.count).dropLast()), at: 0)
                lines.removeLast()
            } else {
                break
            }
        }
        return (lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), paths)
    }

    /// Whether the file is a picture, by its name: shown as a photo rather than a document.
    static func isImage(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension
        return UTType(filenameExtension: ext)?.conforms(to: .image) == true
    }
}
