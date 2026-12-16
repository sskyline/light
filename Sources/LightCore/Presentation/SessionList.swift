import Foundation

/// A single projection feeds the capsule, panel and time labels. Rendering never touches the store.
public struct SessionList: Sendable {
    public let visible: [SessionState]
    public let active: [SessionState]
    public let groups: [SessionGroup]
    public let activeGroups: [SessionGroup]
    public let idleGroups: [SessionGroup]
    public let hasClearableEvents: Bool
    public let activeByAgent: [AgentId: [SessionState]]
    public let activeAgents: [AgentId]
    public let hasUnreadApprovals: Bool
    private let metadata: [String: SessionMetadata]

    public init(_ snapshot: AppStateSnapshot) {
        let metadata = snapshot.metadata
        self.metadata = metadata
        let candidates = snapshot.sessions.filter { session in
            session.status != .idle || session.isPinned || session.hasSubagents ||
            session.unreadApprovals?.isEmpty == false || session.recent.contains { $0.type != .sessionStart }
        }
        let parents: [String: String] = metadata.compactMapValues { item in
            if case let .followUp(parent, _) = item.relationship { return parent }
            return nil
        }
        let knownParents = Set(parents.values)
        // Wait for initial relationship classification to avoid briefly counting children twice.
        // Prominent alerts and pinned work are always visible, including during a slow lookup.
        visible = candidates.filter {
            metadata[$0.key]?.relationship != .pending || $0.hasSubagents || knownParents.contains($0.key) ||
                $0.isPinned || $0.unreadApprovals?.isEmpty == false || $0.status == .error ||
                $0.status == .autoApprovalFailed || $0.status == .waiting
        }
        hasClearableEvents = visible.contains {
            !$0.recent.isEmpty || $0.unreadApprovals?.isEmpty == false ||
            $0.subagents?.contains(where: { !$0.isRunning }) == true
        }
        groups = SessionGroup.make(from: visible, parentKeys: parents)
        hasUnreadApprovals = groups.contains(where: \.hasUnread)
        activeGroups = groups.filter { $0.activity.status != .idle }
        idleGroups = groups.filter { $0.activity.status == .idle }
        active = activeGroups.map(\.activity)
        let grouped = Dictionary(grouping: active, by: \.agent)
        activeByAgent = grouped
        activeAgents = AgentId.displayOrder.filter { grouped[$0] != nil }
    }

    /// A closed panel only needs the first timer displayed in each agent's capsule.
    public func clockInterval(sessionsVisible: Bool, showIdle: Bool) -> TimeInterval? {
        func runs(_ row: SessionState) -> Bool {
            (row.status == .working || row.status == .waiting) && row.startedAt != nil
        }
        if sessionsVisible {
            if visible.contains(where: { runs($0) || $0.activeSubagentCount > 0 }) { return 1 }
            if showIdle && !idleGroups.isEmpty { return 30 }
            if activeGroups.contains(where: { $0.children.contains { $0.status == .idle } }) { return 30 }
        } else if activeByAgent.values.contains(where: { $0.first.map(runs) == true }) {
            return 1
        }
        return nil
    }

    /// Only show extra identifiers for indistinguishable rows. Never use them for actions.
    public func duplicateLabels() -> [String: String] {
        struct Label: Hashable {
            let agent: AgentId
            let name: String
        }
        let buckets = Dictionary(grouping: visible) { row in
            Label(agent: row.agent, name: (title(for: row) ?? row.agent.fullName).lowercased())
        }
        var result: [String: String] = [:]
        for rows in buckets.values where rows.count > 1 {
            let keys = rows.map(\.key).sorted()
            let ids = keys.compactMap { SessionIdentity(key: $0)?.metadataID }
            // UUID prefixes often share a timestamp. Prefer a suffix and extend it on collision.
            // Opaque legacy IDs are never exposed. Their order is independent of activity.
            let suffixes = [4, 6, 8].lazy.map { length in ids.map { String($0.suffix(length)) } }
            let labels = suffixes.first { Set($0).count == keys.count }
            for (i, key) in keys.enumerated() {
                result[key] = labels?[i] ?? String(i + 1)
            }
        }
        return result
    }

    public func title(for session: SessionState) -> String? {
        let prompt = session.lastPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = metadata[session.key]?.title ?? prompt?.split(whereSeparator: \.isNewline).first.map(String.init)
        guard session.agent == .antigravity else { return title }
        if case let .followUp(_, quote) = metadata[session.key]?.relationship {
            let label = quote ? "引用追问" : "追问"
            return title.map { "\(label) · \($0)" } ?? label
        }
        return title ?? "未命名会话"
    }
}

/// Collapsing everything is distinct from letting Light choose the most relevant activity.
public enum SessionSelection: Equatable, Sendable {
    case automatic
    case collapsed
    case selected(String)

    public func expandedKey(in list: SessionList, showIdle: Bool) -> String? {
        switch self {
        case .collapsed:
            return nil
        case .selected(let key):
            let groups = showIdle ? list.groups : list.activeGroups
            if groups.contains(where: { $0.id == key || $0.children.contains { $0.key == key } }) { return key }
        case .automatic:
            break
        }
        return list.active.first?.key
    }
}
