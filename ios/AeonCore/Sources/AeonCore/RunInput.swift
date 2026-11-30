import Foundation

/// Frames the phone sends on an open run stream. Mirrors `RunInput` in `proto/src/lib.rs`.
public enum RunInput: Encodable, Sendable {
    case permissionDecision(requestId: String, allow: Bool, message: String?, updatedInput: JSONValue?, updatedPermissions: JSONValue?)
    case message(text: String, id: String?)
    case interrupt

    private enum CodingKeys: String, CodingKey {
        case type, allow, message, text, id
        case requestId = "request_id"
        case updatedInput = "updated_input"
        case updatedPermissions = "updated_permissions"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .permissionDecision(let requestId, let allow, let message, let updatedInput, let updatedPermissions):
            try c.encode("permission_decision", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(allow, forKey: .allow)
            try c.encodeIfPresent(message, forKey: .message)
            try c.encodeIfPresent(updatedInput, forKey: .updatedInput)
            try c.encodeIfPresent(updatedPermissions, forKey: .updatedPermissions)
        case .message(let text, let id):
            try c.encode("message", forKey: .type)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(id, forKey: .id)
        case .interrupt:
            try c.encode("interrupt", forKey: .type)
        }
    }
}
