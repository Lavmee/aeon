import Foundation

/// Frames the phone sends on an open run stream. Mirrors `RunInput` in `proto/src/lib.rs`.
public enum RunInput: Encodable, Sendable {
    case message(text: String, id: String?)
    case interrupt

    private enum CodingKeys: String, CodingKey {
        case type, text, id
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text, let id):
            try c.encode("message", forKey: .type)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(id, forKey: .id)
        case .interrupt:
            try c.encode("interrupt", forKey: .type)
        }
    }
}
