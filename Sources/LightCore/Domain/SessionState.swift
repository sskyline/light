import Foundation

public struct SubagentState: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String?
    public var status: AgentStatus
    public var currentTool: String?
    public var currentAction: String?
    public var message: String?
    public var startedAt: String
    public var lastEventAt: String
    public var endedAt: String?

    public var isRunning: Bool {
        status == .working || status == .waiting
    }

    public var isFailure: Bool {
        status == .error || status == .autoApprovalFailed
    }

    public init(
        id: String,
        name: String? = nil,
        status: AgentStatus,
        currentTool: String? = nil,
        currentAction: String? = nil,
        message: String? = nil,
        startedAt: String,
        lastEventAt: String,
        endedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.currentTool = currentTool
        self.currentAction = currentAction
        self.message = message
        self.startedAt = startedAt
        self.lastEventAt = lastEventAt
        self.endedAt = endedAt
    }
}

public struct SessionState: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { key }
    /// Only expose a verified provider UUID for copying. The legacy sessionId is abbreviated.
    public var sessionUUID: String? {
        guard let identity = SessionIdentity(key: key), identity.agent == agent else { return nil }
        return identity.metadataID
    }
    public var key: String
    public var agent: AgentId
    public var sessionId: String
    public var status: AgentStatus
    public var pinned: Bool?
    public var jumpTarget: JumpTargetKind?
    public var currentTool: String?
    public var lastPrompt: String?
    public var lastEventAt: String
    public var startedAt: String?
    public var turnEnd: TurnEnd?
    public var unreadApprovals: [LightEvent]?
    public var subagents: [SubagentState]?
    public var recent: [LightEvent]

    public var isPinned: Bool { pinned == true }
    public var activeSubagentCount: Int { subagents?.lazy.filter(\.isRunning).count ?? 0 }
    public var hasSubagents: Bool { subagents?.isEmpty == false }

    public init(
        key: String,
        agent: AgentId,
        sessionId: String,
        status: AgentStatus,
        pinned: Bool? = nil,
        jumpTarget: JumpTargetKind? = nil,
        currentTool: String? = nil,
        lastPrompt: String? = nil,
        lastEventAt: String,
        startedAt: String? = nil,
        turnEnd: TurnEnd? = nil,
        unreadApprovals: [LightEvent]? = nil,
        subagents: [SubagentState]? = nil,
        recent: [LightEvent] = []
    ) {
        self.key = key
        self.agent = agent
        self.sessionId = sessionId
        self.status = status
        self.pinned = pinned
        self.jumpTarget = jumpTarget
        self.currentTool = currentTool
        self.lastPrompt = lastPrompt
        self.lastEventAt = lastEventAt
        self.startedAt = startedAt
        self.turnEnd = turnEnd
        self.unreadApprovals = unreadApprovals
        self.subagents = subagents
        self.recent = recent
    }
}

public struct AppStateSnapshot: Codable, Equatable, Sendable {
    public var sessions: [SessionState]
    public var pinWarning: String?
    // Local titles and relationship hints are not part of the public HTTP response.
    var metadata: [String: SessionMetadata] = [:]
    private enum CodingKeys: CodingKey { case sessions, pinWarning }

    public init(sessions: [SessionState] = [], pinWarning: String? = nil) {
        self.sessions = sessions
        self.pinWarning = pinWarning
    }
}
