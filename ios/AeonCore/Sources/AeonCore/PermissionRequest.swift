import Foundation

/// Claude wants to use a tool and waits for the phone to allow or deny it.
public struct PermissionRequest: Decodable, Sendable, Hashable, Identifiable {
    public let requestId: String
    public let toolName: String
    public let input: JSONValue
    public let toolUseId: String?
    public let description: String?
    /// The call, as the timeline tells of it; by its name alone from a Mac from before the timeline.
    public let tool: Tool

    public var id: String { requestId }

    private enum CodingKeys: String, CodingKey {
        case input, description, tool
        case requestId = "request_id"
        case toolName = "tool_name"
        case toolUseId = "tool_use_id"
    }

    public init(requestId: String, toolName: String, input: JSONValue, toolUseId: String? = nil, description: String? = nil,
                tool: Tool? = nil) {
        self.requestId = requestId
        self.toolName = toolName
        self.input = input
        self.toolUseId = toolUseId
        self.description = description
        self.tool = tool ?? Tool(name: toolName)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        toolName = try c.decode(String.self, forKey: .toolName)
        input = try c.decodeIfPresent(JSONValue.self, forKey: .input) ?? .null
        toolUseId = try c.decodeIfPresent(String.self, forKey: .toolUseId)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        tool = try c.decodeIfPresent(Tool.self, forKey: .tool) ?? Tool(name: toolName)
    }
}
