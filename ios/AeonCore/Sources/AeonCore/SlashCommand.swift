import Foundation

/// A slash command a session can run from the phone: a message `/name args`, which the Mac takes
/// as typed there. Mirrors `SlashCommand` in `proto/src/lib.rs`.
public struct SlashCommand: Decodable, Sendable, Hashable, Identifiable {
    /// Without the slash: `compact`, `code-review`, `engineering:debug`.
    public let name: String
    /// The line Claude Code's own menu shows for it.
    public let description: String
    /// What it takes after the name, as the command says it: `[file]`, `<pr>`.
    public let argumentHint: String?

    public var id: String { name }

    public init(name: String, description: String, argumentHint: String? = nil) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
    }

    private enum CodingKeys: String, CodingKey {
        case name, description
        case argumentHint = "argument_hint"
    }
}
