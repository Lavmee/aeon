import Foundation

/// Where a picture is on the Mac. Transcript lines reach the phone without their pictures' bytes;
/// a picture comes by its place when it is shown. Mirrors `ImageSource` in `proto/src/lib.rs`.
public enum ImageSource: Encodable, Sendable, Hashable {
    /// The `index`-th picture of a transcript line, counted from 0 in the message's blocks in
    /// order, a tool result's own blocks where the result is, and after them the picture files
    /// the line's call gave the person.
    case line(sessionId: String, line: UInt64, index: Int)
    /// A file a phone sent, by the path the Mac gave it.
    case upload(path: String)

    private enum CodingKeys: String, CodingKey {
        case kind, line, index, path
        case sessionId = "session_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .line(let sessionId, let line, let index):
            try container.encode("line", forKey: .kind)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(line, forKey: .line)
            try container.encode(index, forKey: .index)
        case .upload(let path):
            try container.encode("upload", forKey: .kind)
            try container.encode(path, forKey: .path)
        }
    }
}
