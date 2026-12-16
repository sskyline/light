/// Shared by the independent Hook executable and the local listener.
public enum EventEndpoint {
    public static let defaultPort: UInt16 = 51789
    public static let maxBodyBytes = 32 * 1024
}

public enum AgentId: String, Codable, CaseIterable, Hashable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case antigravity = "antigravity"
    case trae = "trae"
}

public enum EventType: String, Codable, Hashable, Sendable {
    case sessionStart = "session_start"
    case sessionEnd = "session_end"
    case userPrompt = "user_prompt"
    case toolUse = "tool_use"
    case approvalRequest = "approval_request"
    case autoApprovalFailed = "auto_approval_failed"
    case toolResult = "tool_result"
    case stop
    case interrupt
    case notification
    case error
    case subagentStart = "subagent_start"
    case subagentStop = "subagent_stop"
}

public struct TerminalPayload: Codable, Equatable, Hashable, Sendable {
    public var kind: String
    public var id: String
    public var session: String?

    public init(kind: String, id: String, session: String? = nil) {
        self.kind = kind
        self.id = id
        self.session = session
    }
}
