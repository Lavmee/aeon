import Foundation

/// Runs an agent on the Mac: resumes `sessionId`, or starts a new session in `cwd`.
public struct RunRequest: Sendable, Hashable {
    public var sessionId: String?
    public var cwd: String?
    public var prompt: String
    /// One of the agent's modes (`AgentMode.id`); the agent's default when `nil`.
    public var permissionMode: String?
    public var model: String?
    /// Whether Claude thinks before it answers; the Mac's settings decide when `nil`.
    public var thinking: Bool?
    /// One of the model's effort levels (`low` to `max`); the model's default when `nil`.
    public var effort: String?
    /// Fast mode, for a model that has it.
    public var fast: Bool?

    public init(sessionId: String? = nil, cwd: String? = nil, prompt: String, permissionMode: String? = nil, model: String? = nil,
                thinking: Bool? = nil, effort: String? = nil, fast: Bool? = nil) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.prompt = prompt
        self.permissionMode = permissionMode
        self.model = model
        self.thinking = thinking
        self.effort = effort
        self.fast = fast
    }
}
