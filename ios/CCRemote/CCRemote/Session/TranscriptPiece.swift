import CCRemoteCore
import Foundation

/// What one transcript line contributes to the chat.
enum TranscriptPiece: Equatable {
    /// What you wrote, and the line's pictures you sent with it, by their numbers in the line.
    case userText(String, pictures: [PicturePlace] = [])
    case assistantText(String)
    /// What Claude thought before going on; empty when it kept the words to itself.
    case thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    /// `hunks`: what an edit changed, with line numbers, when the line says (`[]` for a new file).
    /// `pictures`: the result's pictures, by their numbers in the line (a screenshot, a picture read).
    case toolResult(toolUseId: String, isError: Bool, output: String, hunks: [FileEdit.Hunk]? = nil, pictures: [PicturePlace] = [])
    case notice(String)
    /// A task Claude left running in the background (a command, an agent) ended: the call that
    /// started it, how (`completed`, `failed`, `killed`), and a command's exit code when told.
    case taskEnded(toolUseId: String, status: String, exitCode: Int?)
}
