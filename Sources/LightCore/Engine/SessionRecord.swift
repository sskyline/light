import Foundation

/// Hook timestamps order history. Local monotonic time drives deadlines even if wall time changes.
struct SessionTime: Sendable {
    let wall: Date
    let uptime: TimeInterval

    var timestamp: String { ISO8601Date.string(from: wall) }
}

public struct SessionTimeouts: Sendable {
    public var doneLingerSeconds: TimeInterval
    public var errorLingerSeconds: TimeInterval
    public var staleWorkingSeconds: TimeInterval
    public var staleWaitingSeconds: TimeInterval
    public var subagentStaleWorkingSeconds: TimeInterval
    public var idleGCSeconds: TimeInterval

    public init(
        doneLingerSeconds: TimeInterval = 8,
        errorLingerSeconds: TimeInterval = 5,
        staleWorkingSeconds: TimeInterval = 4 * 60,
        staleWaitingSeconds: TimeInterval = 60,
        subagentStaleWorkingSeconds: TimeInterval = 4 * 60,
        idleGCSeconds: TimeInterval = 60 * 60
    ) {
        self.doneLingerSeconds = doneLingerSeconds
        self.errorLingerSeconds = errorLingerSeconds
        self.staleWorkingSeconds = staleWorkingSeconds
        self.staleWaitingSeconds = staleWaitingSeconds
        self.subagentStaleWorkingSeconds = subagentStaleWorkingSeconds
        self.idleGCSeconds = idleGCSeconds
    }

    public static let `default` = SessionTimeouts()
}

struct SessionTurn: Sendable {
    var identity = TurnIdentity()
    var activity: Activity?
    var currentTool: String?
    var startedAt: String?
    var end: TurnEnd?

    enum Activity: Sendable {
        case working
        case waiting
    }

    mutating func finish(_ type: TurnEnd.Kind, at timestamp: String) {
        activity = nil
        currentTool = nil
        end = TurnEnd(type: type, timestamp: timestamp)
    }
}

struct ChildTask: Sendable {
    var state: SubagentState
    var turn = TurnIdentity()
    var deadline: TimeInterval?

    mutating func finish(at timestamp: String) {
        if !state.isFailure { state.status = .done }
        state.currentTool = nil
        state.currentAction = nil
        if state.endedAt == nil { state.endedAt = timestamp }
        state.lastEventAt = timestamp
        deadline = nil
    }
}

/// The single source of truth for a session. Alerts never replace the underlying activity.
struct SessionRecord: Sendable {
    let identity: SessionIdentity
    var turn = SessionTurn()
    var children: [String: ChildTask] = [:]
    var isPinned = false
    var lastPrompt: String?
    var lastEventAt: String
    var recent: [LightEvent] = []
    var unread: [LightEvent] = []
    var cwd: String?
    var ended = false

    var activityDeadline: TimeInterval?
    var errorDeadline: TimeInterval?
    var denialDeadline: TimeInterval?
    var doneDeadline: TimeInterval?
    var gcDeadline: TimeInterval?

    var key: String { identity.key }
    var active: Bool { turn.activity != nil || children.values.contains { $0.state.isRunning } }
    var hasAlert: Bool { errorDeadline != nil || denialDeadline != nil }

    var status: AgentStatus {
        if errorDeadline != nil { return .error }
        if denialDeadline != nil { return .autoApprovalFailed }
        if turn.activity == .waiting || children.values.contains(where: { $0.state.status == .waiting }) {
            return .waiting
        }
        if active { return .working }
        return doneDeadline != nil ? .done : .idle
    }

    var nextDeadline: TimeInterval? {
        // Active sessions are ineligible for collection. A zero GC interval must not spin.
        let gc = status == .idle ? gcDeadline : nil
        let own = [activityDeadline, doneDeadline, errorDeadline, denialDeadline, gc].compactMap { $0 }.min()
        return children.values.reduce(own) { earliest, task in
            guard let expiry = task.deadline else { return earliest }
            return min(earliest ?? expiry, expiry)
        }
    }

    mutating func record(_ event: LightEvent) {
        recent.insert(event, at: 0)
        if recent.count > SessionEngine.recentCap { recent.removeLast() }
    }

    mutating func clearAlerts() {
        errorDeadline = nil
        denialDeadline = nil
    }

    mutating func scheduleGC(at now: TimeInterval, timeouts: SessionTimeouts) {
        gcDeadline = isPinned || !unread.isEmpty ? nil : now + timeouts.idleGCSeconds
    }

    mutating func updateActivityDeadline(at now: TimeInterval, timeouts: SessionTimeouts) {
        switch turn.activity {
        case .waiting: activityDeadline = now + timeouts.staleWaitingSeconds
        case .working: activityDeadline = now + timeouts.staleWorkingSeconds
        case nil: activityDeadline = nil
        }
    }

    mutating func reconcileChildren(wasActive: Bool, at timestamp: String, now: TimeInterval, timeouts: SessionTimeouts) {
        if active {
            if turn.startedAt == nil { turn.startedAt = timestamp }
            doneDeadline = nil
            // Child progress keeps a working parent alive, but cannot extend a pending approval.
            if turn.activity == .working { activityDeadline = now + timeouts.staleWorkingSeconds }
        } else if wasActive {
            turn.end = TurnEnd(type: errorDeadline == nil ? .stop : .error, timestamp: timestamp)
            if !hasAlert { doneDeadline = now + timeouts.doneLingerSeconds }
        }
        if !active && !hasAlert && doneDeadline == nil { turn.startedAt = nil }
    }

    func snapshot() -> SessionState {
        let ordered = children.isEmpty ? nil : Self.sortedChildren(children.values)
        return SessionState(
            key: key, agent: identity.agent, sessionId: identity.displayID, status: status,
            pinned: isPinned ? true : nil, currentTool: turn.currentTool, lastPrompt: lastPrompt,
            lastEventAt: lastEventAt, startedAt: turn.startedAt, turnEnd: active ? nil : turn.end,
            unreadApprovals: unread.isEmpty ? nil : unread, subagents: ordered, recent: recent
        )
    }

    private static func sortedChildren(_ children: Dictionary<String, ChildTask>.Values) -> [SubagentState] {
        // Parse each date once, outside the comparison loop.
        children.map { ($0.state, ISO8601Date.parse($0.state.lastEventAt) ?? .distantPast) }
            .sorted { a, b in
                let lhs = a.0.status.priority, rhs = b.0.status.priority
                if lhs != rhs { return lhs < rhs }
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.id < b.0.id
            }.map(\.0)
    }
}
