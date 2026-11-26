import CCRemoteCore
import Foundation

/// Everything known about one tool call, for its sheet.
struct ToolDetail: Identifiable {
    let id: String
    let tool: String
    let input: JSONValue
    let output: String?
    /// The result's pictures, on the Mac.
    let pictures: [PictureItem]
    let state: ToolCall.State
    let startedAt: Date?
    let finishedAt: Date?
    /// The session's folder: paths in it are shown from it.
    let cwd: String?

    var failed: Bool { state == .failed }

    /// How long it ran, once it ended.
    var duration: Duration? {
        guard let startedAt, let finishedAt, finishedAt >= startedAt else { return nil }
        return .seconds(finishedAt.timeIntervalSince(startedAt))
    }
}
