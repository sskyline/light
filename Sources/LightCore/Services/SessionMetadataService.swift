import Foundation

struct SessionMetadata: Equatable, Sendable {
    enum Relationship: Equatable, Sendable {
        case pending
        case unknown
        case root
        case followUp(parentKey: String, quote: Bool)
        case child(parentID: String, name: String?)
        case internalThread
    }

    var title: String?
    var relationship: Relationship
}

struct MetadataQuery: Sendable {
    let identity: SessionIdentity
    let ticket: UInt64
    let includeTitles: Bool
}

protocol MetadataReading: Sendable {
    func read(_ queries: [MetadataQuery]) async -> [String: SessionMetadata]
}

/// One reader per profile. Synchronous filesystem calls run on a utility queue, never on the
/// state queue, MainActor or Swift's cooperative executor.
final class LocalMetadataReader: MetadataReading, @unchecked Sendable {
    private let io = DispatchQueue(label: "com.light.metadata", qos: .utility)
    private var codex: CodexThreadReader
    private var claude: ClaudeTitleReader
    private let geminiHome: String

    init(paths: AgentConfigPaths) {
        codex = CodexThreadReader(home: paths.codexDir)
        claude = ClaudeTitleReader(home: paths.claudeDir)
        geminiHome = (paths.homeDir as NSString).appendingPathComponent(".gemini")
    }

    func read(_ queries: [MetadataQuery]) async -> [String: SessionMetadata] {
        await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: self.load(queries)) }
        }
    }

    private func load(_ queries: [MetadataQuery]) -> [String: SessionMetadata] {
        let codexQueries = queries.filter { $0.identity.agent == .codex }
        let threads = codex.read(ids: codexQueries.map(\.identity.id), includeTitles: codexQueries.contains(where: \.includeTitles))
        let claudeIDs = queries.filter { $0.identity.agent == .claudeCode && $0.includeTitles }.map(\.identity.id)
        let names = claude.read(ids: claudeIDs)
        var result: [String: SessionMetadata] = [:]
        for query in queries {
            let identity = query.identity
            switch identity.agent {
            case .codex:
                guard let info = threads[identity.id] else { continue }
                let relationship: SessionMetadata.Relationship
                switch info.kind {
                case .root: relationship = info.relationshipKnown ? .root : .unknown
                case .subagent(let parent, let name): relationship = .child(parentID: parent, name: name)
                case .internalOther: relationship = .internalThread
                }
                result[identity.key] = SessionMetadata(title: info.title, relationship: relationship)
            case .claudeCode:
                result[identity.key] = SessionMetadata(title: names[identity.id], relationship: .root)
            case .antigravity:
                let info = AntigravityConversationInfo.read(sessionID: identity.id, geminiHome: geminiHome,
                                                               includeTitles: query.includeTitles)
                let relationship: SessionMetadata.Relationship
                if let parent = info.parentID {
                    let parentKey = SessionIdentity(agent: .antigravity, rawID: parent).key
                    relationship = .followUp(parentKey: parentKey, quote: info.isQuote)
                } else {
                    relationship = info.relationshipKnown ? .root : .unknown
                }
                result[identity.key] = SessionMetadata(title: info.title, relationship: relationship)
            case .trae:
                break
            }
        }
        return result
    }
}

/// All mutations happen on StateStore.queue. A ticket belongs to one lifetime of a row.
/// Removing a row and receiving a new event for the same ID invalidates any outstanding reply.
struct SessionMetadataService {
    private struct Entry {
        let identity: SessionIdentity
        let ticket: UInt64
        var active: Bool
        var titleChecked = false
        var retry: TitleRetry?
        var lastCheck: Date?
    }

    private var nextTicket: UInt64 = 0
    private var entries: [String: Entry] = [:]
    private var panelVisible = false
    private(set) var values: [String: SessionMetadata] = [:]

    mutating func remove(_ key: String) {
        entries.removeValue(forKey: key)
        values.removeValue(forKey: key)
    }

    @discardableResult
    mutating func observe(_ session: SessionRecord) -> Bool {
        guard session.identity.metadataID != nil else { return false }
        let key = session.key
        let active = session.status != .idle
        if var entry = entries[key] {
            guard entry.active != active else { return false }
            entry.active = active
            entries[key] = entry
            return true
        }
        guard active || session.isPinned || !session.children.isEmpty || !session.unread.isEmpty ||
                session.recent.contains(where: { $0.type != .sessionStart }) else { return false }
        nextTicket &+= 1
        entries[key] = Entry(identity: session.identity, ticket: nextTicket, active: active)
        values[key] = SessionMetadata(relationship: session.identity.agent == .claudeCode ? .root : .pending)
        return true
    }

    mutating func showTitles(_ visible: Bool, at now: Date) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        guard visible else { return }
        // Pick up edited titles when reopening the panel, without polling a hidden window.
        for (key, entry) in entries {
            if !entry.titleChecked || entry.lastCheck.map({ now.timeIntervalSince($0) >= 5 }) == true {
                entries[key]?.titleChecked = false
                entries[key]?.retry = nil
            }
        }
    }

    // A slow disk must never leave a working session hidden indefinitely.
    mutating func revealPending() -> Bool {
        var changed = false
        for key in Array(values.keys) where values[key]?.relationship == .pending {
            values[key]?.relationship = .unknown
            changed = true
        }
        return changed
    }

    func plan(at now: Date) -> (queries: [MetadataQuery], retryAt: Date?) {
        var pending: [Entry] = []
        var ready: [Entry] = []
        var next: Date?
        for (key, entry) in entries {
            guard let value = values[key] else { continue }
            if value.relationship == .pending {
                pending.append(entry)
                continue
            }
            let needsRelationship = value.relationship == .unknown && (entry.active || panelVisible)
            let needsTitle = panelVisible && (!entry.titleChecked || value.title == nil)
            guard needsRelationship || needsTitle else { continue }
            if let retry = entry.retry, retry.after > now, !(panelVisible && !entry.titleChecked) {
                next = min(next ?? retry.after, retry.after)
            } else {
                ready.append(entry)
            }
        }
        // Resolve unknown families before scanning any title files.
        let includeTitles = panelVisible && pending.isEmpty
        let batch = (pending.isEmpty ? ready : pending).sorted { a, b in
            a.active == b.active ? a.ticket < b.ticket : a.active
        }.prefix(32)
        return (batch.map { MetadataQuery(identity: $0.identity, ticket: $0.ticket, includeTitles: includeTitles) }, next)
    }

    mutating func complete(_ batch: [MetadataQuery], with results: [String: SessionMetadata],
                           at now: Date) -> (actions: [SessionInput], changed: Bool) {
        var actions: [SessionInput] = []
        var changed = false
        for query in batch {
            let key = query.identity.key
            guard var entry = entries[key], entry.ticket == query.ticket, let old = values[key] else { continue }
            var result = results[key] ?? SessionMetadata(relationship: .unknown)
            if result.relationship == .unknown && old.relationship != .pending { result.relationship = old.relationship }
            result.title = result.title ?? old.title
            switch result.relationship {
            case let .child(parent, name):
                actions.append(.adopt(child: key, parentID: parent, name: name))
            case .internalThread:
                actions.append(.ignore(key))
            default:
                break
            }
            entry.lastCheck = now
            entry.titleChecked = entry.titleChecked || query.includeTitles
            let missed = result.relationship == .unknown || (query.includeTitles && result.title == nil)
            entry.retry = missed ? TitleRetry(previous: entry.retry, now: now) : nil
            entries[key] = entry
            if result != old {
                values[key] = result
                changed = true
            }
        }
        return (actions, changed)
    }
}
