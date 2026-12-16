import Foundation

/// A panel row and its visible follow-ups. Events and actions still belong to individual sessions.
public struct SessionGroup: Identifiable, Sendable {
    public var id: String { root.key }
    public let root: SessionState
    public let children: [SessionState]
    public let activity: SessionState
    public let latest: SessionState
    private let sortTime: Date
    public let isPinned: Bool
    public let hasUnread: Bool

    public static func make(from sessions: [SessionState], parentKeys: [String: String]) -> [SessionGroup] {
        let visible = Set(sessions.map(\.key))
        func rootKey(for session: SessionState) -> String {
            var key = session.key
            var visited = Set<String>()
            while let parent = parentKeys[key], visible.contains(parent) {
                guard visited.insert(key).inserted else { return session.key }
                key = parent
            }
            return key
        }
        let members = Dictionary(grouping: sessions, by: rootKey)
        let times = Dictionary(uniqueKeysWithValues: sessions.map {
            ($0.key, ISO8601Date.parse($0.lastEventAt) ?? .distantPast)
        })
        func time(_ session: SessionState) -> Date { times[session.key] ?? .distantPast }
        var groups = [SessionGroup]()
        for root in sessions {
            guard let family = members[root.key] else { continue }
            let children = family.filter { $0.key != root.key }.sorted { time($0) > time($1) }
            let activity = family.min { a, b in
                if a.status.priority != b.status.priority { return a.status.priority < b.status.priority }
                return time(a) > time(b)
            } ?? root
            let latest = family.max { time($0) < time($1) } ?? root
            let sortTime = children.isEmpty ? root.turnEnd.flatMap { ISO8601Date.parse($0.timestamp) } ?? time(root) : time(latest)
            groups.append(SessionGroup(root: root, children: children, activity: activity, latest: latest, sortTime: sortTime,
                                       isPinned: family.contains(where: \.isPinned),
                                       hasUnread: family.contains { $0.unreadApprovals?.isEmpty == false }))
        }
        return groups.sorted { a, b in
            if a.activity.status.priority != b.activity.status.priority {
                return a.activity.status.priority < b.activity.status.priority
            }
            // Preserve the store's order for active sessions with the same priority.
            guard a.activity.status == .idle else { return false }
            if a.isPinned != b.isPinned { return a.isPinned }
            return a.sortTime > b.sortTime
        }
    }
}
