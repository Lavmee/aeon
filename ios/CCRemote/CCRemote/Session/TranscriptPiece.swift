import CCRemoteCore
import Foundation

/// What one transcript line contributes to the chat.
enum TranscriptPiece: Equatable {
    case userText(String)
    case assistantText(String)
    /// What Claude thought before going on; empty when it kept the words to itself.
    case thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    /// `hunks`: what an edit changed, with line numbers, when the line says (`[]` for a new file).
    case toolResult(toolUseId: String, isError: Bool, output: String, hunks: [FileEdit.Hunk]? = nil)
    case notice(String)
    /// A task Claude left running in the background (a command, an agent) ended: the call that
    /// started it, how (`completed`, `failed`, `killed`), and a command's exit code when told.
    case taskEnded(toolUseId: String, status: String, exitCode: Int?)
}
