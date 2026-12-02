import Foundation

/// A decision the agent waits on: a call it wants to make, its questions, or its plan.
public struct PermissionRequest: Decodable, Sendable, Hashable, Identifiable {
    public let requestId: String
    public let toolName: String
    public let input: JSONValue
    public let toolUseId: String?
    public let description: String?
    /// The call, as the timeline tells of it; by its name alone from a Mac from before the timeline.
    public let tool: Tool
    /// What the decision is, and the replies the agent takes; `unknown` from a Mac from before.
    public let ask: Ask
    /// The call the asking call is made under: for a subagent's, the call that started the
    /// subagent.
    public let parentCall: String?

    public var id: String { requestId }

    private enum CodingKeys: String, CodingKey {
        case input, description, tool, ask
        case requestId = "request_id"
        case toolName = "tool_name"
        case toolUseId = "tool_use_id"
        case parentCall = "parent_call"
    }

    public init(requestId: String, toolName: String, input: JSONValue, toolUseId: String? = nil, description: String? = nil,
                tool: Tool? = nil, ask: Ask = .unknown, parentCall: String? = nil) {
        self.requestId = requestId
        self.toolName = toolName
        self.input = input
        self.toolUseId = toolUseId
        self.description = description
        self.tool = tool ?? Tool(name: toolName)
        self.ask = ask
        self.parentCall = parentCall
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        toolName = try c.decode(String.self, forKey: .toolName)
        input = try c.decodeIfPresent(JSONValue.self, forKey: .input) ?? .null
        toolUseId = try c.decodeIfPresent(String.self, forKey: .toolUseId)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        tool = try c.decodeIfPresent(Tool.self, forKey: .tool) ?? Tool(name: toolName)
        ask = try c.decodeIfPresent(Ask.self, forKey: .ask) ?? .unknown
        parentCall = try c.decodeIfPresent(String.self, forKey: .parentCall)
    }
}
