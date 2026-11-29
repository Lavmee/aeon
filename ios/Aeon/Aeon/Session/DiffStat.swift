import AeonCore
import Foundation

/// Lines added and removed by an Edit, MultiEdit or Write call, from its input.
struct DiffStat: Hashable, Sendable, Codable {
    let added: Int
    let removed: Int

    init(added: Int, removed: Int) {
        self.added = added
        self.removed = removed
    }

    init?(tool: String, input: JSONValue) {
        guard let hunks = FileEdit.hunks(tool: tool, input: input) else { return nil }
        self.init(hunks)
    }

    init(_ hunks: [FileEdit.Hunk]) {
        added = hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .added }.count }
        removed = hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .removed }.count }
    }
}

/// What an edit did to a file, as lines: the ones it kept around the change, removed and added.
/// With their numbers in the file when the edit's result tells them; from the call's input alone,
/// what it was asked to replace and with what, they aren't known. Each edit's numbers are those of
/// the file as that edit left it: a later edit may have moved them.
struct FileEdit: Hashable, Sendable {
    struct Line: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case kept
            case added
            case removed
        }

        let kind: Kind
        let text: String
        /// Its number in the file before the edit, and after it.
        var old: Int?
        var new: Int?
    }

    struct Hunk: Hashable, Sendable {
        let lines: [Line]
        /// Where it starts in the file before and after, and how many lines it spans in each.
        var oldStart: Int?
        var oldCount = 0
        var newStart: Int?
        var newCount = 0
        /// The file was made by the edit: all of it is new.
        var isNewFile = false

        /// `@@ -5,8 +5,11 @@`, when the numbers are known.
        var header: String? {
            guard let oldStart, let newStart else { return nil }
            return "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"
        }

        var hasNumbers: Bool { lines.contains { $0.old != nil || $0.new != nil } }
    }

    let toolUseId: String
    /// The path as the call gave it.
    let path: String
    let hunks: [Hunk]

    /// The hunks of an Edit, MultiEdit or Write call; `nil` for other tools.
    static func hunks(tool: String, input: JSONValue) -> [Hunk]? {
        switch tool {
        case "Edit":
            return [hunk(old: input["old_string"]?.string ?? "", new: input["new_string"]?.string ?? "")]
        case "MultiEdit":
            return (input["edits"]?.array ?? []).map {
                hunk(old: $0["old_string"]?.string ?? "", new: $0["new_string"]?.string ?? "")
            }
        case "Write":
            return [newFile(input["content"]?.string ?? "")]
        default:
            return nil
        }
    }

    /// A file a Write gave all of: every line added, numbered from 1.
    static func newFile(_ content: String) -> Hunk {
        let numbered = lines(content).enumerated().map { Line(kind: .added, text: $0.element, new: $0.offset + 1) }
        return Hunk(lines: numbered, oldStart: 0, oldCount: 0, newStart: numbered.isEmpty ? 0 : 1, newCount: numbered.count, isNewFile: true)
    }

    /// The hunks of an edit's result (`structuredPatch`), numbered as the file was before and after
    /// it. `[]` for a file the edit made, whose result has none.
    static func hunks(patch: JSONValue) -> [Hunk]? {
        guard let items = patch.array else { return nil }
        return items.compactMap { item in
            guard let oldStart = item["oldStart"]?.number.map(Int.init), let newStart = item["newStart"]?.number.map(Int.init),
                  let texts = item["lines"]?.array?.compactMap(\.string)
            else { return nil }
            var old = oldStart
            var new = newStart
            var lines: [Line] = []
            for text in texts {
                switch text.first {
                case "-":
                    lines.append(Line(kind: .removed, text: String(text.dropFirst()), old: old))
                    old += 1
                case "+":
                    lines.append(Line(kind: .added, text: String(text.dropFirst()), new: new))
                    new += 1
                case "\\":
                    // `\ No newline at end of file`: about the line before, not one of the file's.
                    continue
                default:
                    lines.append(Line(kind: .kept, text: String(text.dropFirst()), old: old, new: new))
                    old += 1
                    new += 1
                }
            }
            return Hunk(lines: lines, oldStart: oldStart, oldCount: item["oldLines"]?.number.map(Int.init) ?? old - oldStart,
                        newStart: newStart, newCount: item["newLines"]?.number.map(Int.init) ?? new - newStart)
        }
    }

    /// The lines of `old` and `new`, the ones both have kept as they are.
    private static func hunk(old: String, new: String) -> Hunk {
        let before = lines(old)
        let after = lines(new)
        let difference = after.difference(from: before)
        var removed = Set<Int>()
        var added = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        // Walk both: kept lines once, a change's removed lines before its added ones.
        var result: [Line] = []
        var i = 0
        var j = 0
        while i < before.count || j < after.count {
            if i < before.count, removed.contains(i) {
                result.append(Line(kind: .removed, text: before[i]))
                i += 1
            } else if j < after.count, added.contains(j) {
                result.append(Line(kind: .added, text: after[j]))
                j += 1
            } else {
                if i < before.count {
                    result.append(Line(kind: .kept, text: before[i]))
                } else if j < after.count {
                    result.append(Line(kind: .kept, text: after[j]))
                }
                i += 1
                j += 1
            }
        }
        return Hunk(lines: result)
    }

    private static func lines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if text.hasSuffix("\n") { lines.removeLast() }
        return lines
    }
}
