import Foundation

/// A single projection feeds the capsule, panel and time labels. Rendering never touches the store.
public struct SessionList: Sendable {
    public let visible: [SessionState]
    public let active: [SessionState]
    public let groups: [SessionGroup]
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
                $0.isPinned || $0.status == .error || $0.status == .autoApprovalFailed || $0.status == .waiting
        }
        groups = SessionGroup.make(from: visible, parentKeys: parents)
        hasUnreadApprovals = groups.contains(where: \.hasUnread)
        active = groups.map(\.activity).filter { $0.status != .idle }
        let grouped = Dictionary(grouping: active, by: \.agent)
        activeByAgent = grouped
        activeAgents = AgentId.displayOrder.filter { grouped[$0] != nil }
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
