import Foundation

/// Claude wants to use a tool and waits for the phone to allow or deny it.
public struct PermissionRequest: Decodable, Sendable, Hashable, Identifiable {
    public let requestId: String
    public let toolName: String
    public let input: JSONValue
    public let toolUseId: String?
    public let description: String?

    public var id: String { requestId }

    private enum CodingKeys: String, CodingKey {
        case input, description
        case requestId = "request_id"
        case toolName = "tool_name"
        case toolUseId = "tool_use_id"
    }

    public init(requestId: String, toolName: String, input: JSONValue, toolUseId: String? = nil, description: String? = nil) {
        self.requestId = requestId
        self.toolName = toolName
        self.input = input
        self.toolUseId = toolUseId
        self.description = description
    }
}
