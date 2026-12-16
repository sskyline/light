import Foundation

// Keep tool formatting and child sorting out of the per-event reducer.
// Only snapshots shown to the user or returned by /state need this work.
private extension ChildTask {
    func snapshot() -> SubagentState {
        var child = state
        if let toolEvent {
            child.currentTool = toolEvent.tool ?? toolEvent.message
            child.currentAction = ToolActivity.toolActivityLabel(toolEvent)
        }
        return child
    }
}

extension SessionRecord {
    func snapshot() -> SessionState {
        let ordered = children.isEmpty ? nil : Self.sortedChildren(children.values)
        return SessionState(
            key: key, agent: identity.agent, sessionId: identity.displayID, status: status,
            pinned: isPinned ? true : nil, currentTool: turn.toolEvent?.tool ?? turn.toolEvent?.message,
            lastPrompt: lastPrompt,
            lastEventAt: lastEventAt, startedAt: turn.startedAt, turnEnd: active ? nil : turn.end,
            unreadApprovals: unread.isEmpty ? nil : unread, subagents: ordered, recent: recent
        )
    }

    private static func sortedChildren(_ children: Dictionary<String, ChildTask>.Values) -> [SubagentState] {
        // Parse each date once, outside the comparison loop.
        children.map { ($0.snapshot(), ISO8601Date.parse($0.state.lastEventAt) ?? .distantPast) }
            .sorted { a, b in
                let lhs = a.0.status.priority, rhs = b.0.status.priority
                if lhs != rhs { return lhs < rhs }
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.id < b.0.id
            }.map(\.0)
    }
}
