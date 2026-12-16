/// The local POST /event contract. Optional keys can be added without updating older clients.
/// An omitted terminal preserves the previous host. An explicit null clears it.
public struct RawIncomingEvent: Equatable, Sendable {
    public var agent: AgentId
    public var type: EventType
    public var sessionId: String?
    public var parentSessionId: String?
    public var subagentId: String?
    public var subagentName: String?
    public var turnId: String?
    public var cwd: String?
    public var terminal: TerminalPayload?
    public var terminalProvided: Bool
    public var tool: String?
    public var toolTarget: String?
    public var toolCallId: String?
    public var message: String?
    public var timestamp: String?
    public var autoApprovalFailed: Bool
    public var isInternalPrompt: Bool

    public init(
        agent: AgentId,
        type: EventType,
        sessionId: String? = nil,
        parentSessionId: String? = nil,
        subagentId: String? = nil,
        subagentName: String? = nil,
        turnId: String? = nil,
        cwd: String? = nil,
        terminal: TerminalPayload? = nil,
        terminalProvided: Bool = false,
        tool: String? = nil,
        toolTarget: String? = nil,
        toolCallId: String? = nil,
        message: String? = nil,
        timestamp: String? = nil,
        autoApprovalFailed: Bool = false,
        isInternalPrompt: Bool = false
    ) {
        self.agent = agent
        self.type = type
        self.sessionId = sessionId
        self.parentSessionId = parentSessionId
        self.subagentId = subagentId
        self.subagentName = subagentName
        self.turnId = turnId
        self.cwd = cwd
        self.terminal = terminal
        self.terminalProvided = terminalProvided || terminal != nil
        self.tool = tool
        self.toolTarget = toolTarget
        self.toolCallId = toolCallId
        self.message = message
        self.timestamp = timestamp
        self.autoApprovalFailed = autoApprovalFailed
        self.isInternalPrompt = isInternalPrompt
    }
}

extension RawIncomingEvent: Codable {
    private enum Key: String, CodingKey {
        case agent, type, sessionId, parentSessionId, subagentId, subagentName, turnId, cwd, terminal
        case tool, toolTarget, toolCallId, message, timestamp, autoApprovalFailed, internalPrompt
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        func text(_ field: Key) throws -> String? { try fields.decodeIfPresent(String.self, forKey: field) }
        try self.init(
            agent: fields.decode(AgentId.self, forKey: .agent), type: fields.decode(EventType.self, forKey: .type),
            sessionId: text(.sessionId), parentSessionId: text(.parentSessionId),
            subagentId: text(.subagentId), subagentName: text(.subagentName),
            turnId: text(.turnId), cwd: text(.cwd),
            terminal: fields.decodeIfPresent(TerminalPayload.self, forKey: .terminal),
            terminalProvided: fields.contains(.terminal), tool: text(.tool),
            toolTarget: text(.toolTarget), toolCallId: text(.toolCallId),
            message: text(.message), timestamp: text(.timestamp),
            autoApprovalFailed: fields.decodeIfPresent(Bool.self, forKey: .autoApprovalFailed) ?? false,
            isInternalPrompt: fields.decodeIfPresent(Bool.self, forKey: .internalPrompt) ?? false
        )
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encode(agent, forKey: .agent)
        try fields.encode(type, forKey: .type)
        try fields.encodeIfPresent(sessionId, forKey: .sessionId)
        try fields.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try fields.encodeIfPresent(subagentId, forKey: .subagentId)
        try fields.encodeIfPresent(subagentName, forKey: .subagentName)
        try fields.encodeIfPresent(turnId, forKey: .turnId)
        try fields.encodeIfPresent(cwd, forKey: .cwd)
        if terminalProvided || terminal != nil { try fields.encode(terminal, forKey: .terminal) }
        try fields.encodeIfPresent(tool, forKey: .tool)
        try fields.encodeIfPresent(toolTarget, forKey: .toolTarget)
        try fields.encodeIfPresent(toolCallId, forKey: .toolCallId)
        try fields.encodeIfPresent(message, forKey: .message)
        try fields.encodeIfPresent(timestamp, forKey: .timestamp)
        if autoApprovalFailed { try fields.encode(true, forKey: .autoApprovalFailed) }
        if isInternalPrompt { try fields.encode(true, forKey: .internalPrompt) }
    }
}
