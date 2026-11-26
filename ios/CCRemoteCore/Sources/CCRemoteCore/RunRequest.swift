import Foundation

/// Runs Claude Code on the Mac: resumes `sessionId`, or starts a new session in `cwd`.
public struct RunRequest: Sendable, Hashable {
    public var sessionId: String?
    public var cwd: String?
    public var prompt: String
    public var permissionMode: PermissionMode?
    public var model: String?
    /// Whether Claude thinks before it answers; the Mac's settings decide when `nil`.
    public var thinking: Bool?
    /// One of the model's effort levels (`low` to `max`); the model's default when `nil`.
    public var effort: String?
    /// Fast mode, for a model that has it.
    public var fast: Bool?

    public init(sessionId: String? = nil, cwd: String? = nil, prompt: String, permissionMode: PermissionMode? = nil, model: String? = nil,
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

/// The permission modes `cc-remoted` accepts from a phone by default.
public enum PermissionMode: String, Sendable, CaseIterable, Hashable {
    /// Ask before edits and commands.
    case standard = "default"
    case acceptEdits
    /// Claude decides which actions are safe and asks only about risky ones.
    case auto
    case plan
}
