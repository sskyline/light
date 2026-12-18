import Foundation

/// Inputs from Hooks, background lookups, user actions and the timer driver all follow the same path.
enum SessionInput: Sendable {
    case hook(RawIncomingEvent)
    case deadline(String)
    case adopt(child: String, parentID: String, name: String?)
    case ignore(String)
    case denial(thread: String, turn: String?, reason: String?)
    case edit(SessionEdit)
}

/// The only state changes the session panel can request.
public enum SessionEdit: Sendable {
    case acknowledge(key: String, approvalIDs: Set<Int>?)
    case clearEvents
    case remove(String)
    case pin(key: String, pinned: Bool)
}

/// A description of work for the store. The engine does no I/O and creates no timers or tasks.
struct SessionChanges {
    var touched: Set<String> = []
    var removed: Set<String> = []
    var host: HostUpdate?
    var savePins = false
    var immediate = false
    var event: LightEvent?

    struct HostUpdate {
        let key: String
        let terminal: TerminalPayload?
        let preserveExisting: Bool
    }

    var changed: Bool { !touched.isEmpty || !removed.isEmpty }
}

struct SessionEngine: Sendable {
    static let recentCap = 30
    static let subagentCap = 50
    static let hintWindow = 512

    let timeouts: SessionTimeouts
    private(set) var sessions: [String: SessionRecord] = [:]
    private(set) var order: [String] = []
    var routes: [String: ChildRoute] = [:]
    private(set) var ignored: Set<String> = []
    private var recentRoutes = Set<String>()
    private var recentIgnored = Set<String>()
    private var approvalSequence = 0

    init(timeouts: SessionTimeouts = .init()) {
        self.timeouts = timeouts
    }

    mutating func reduce(_ input: SessionInput, at now: SessionTime) -> SessionChanges {
        var changes = SessionChanges()
        switch input {
        case .hook(let raw):
            ingest(raw, at: now, changes: &changes)
        case .deadline(let key):
            expire(key, at: now, changes: &changes)
        case let .adopt(child, parentID, name):
            guard let identity = SessionIdentity(key: child) else { break }
            let parent = SessionIdentity(agent: identity.agent, rawID: parentID)
            adopt(identity, into: root(of: parent), name: name, at: now, changes: &changes)
        case .ignore(let key):
            if recentIgnored.count >= Self.hintWindow {
                ignored = recentIgnored
                recentIgnored.removeAll(keepingCapacity: true)
            }
            ignored.insert(key)
            recentIgnored.insert(key)
            remove(key, changes: &changes)
        case let .denial(thread, turn, reason):
            recordDenial(thread: thread, turn: turn, reason: reason, at: now, changes: &changes)
        case .edit(let edit):
            apply(edit, at: now, changes: &changes)
        }
        return changes
    }

    private mutating func apply(_ edit: SessionEdit, at now: SessionTime, changes: inout SessionChanges) {
        switch edit {
        case let .acknowledge(key, ids):
            guard var session = sessions[key], !session.unread.isEmpty else { break }
            if let ids {
                let count = session.unread.count
                session.unread.removeAll { $0.approvalId.map(ids.contains) == true }
                guard count != session.unread.count else { break }
            } else {
                session.unread.removeAll()
            }
            session.scheduleGC(at: now.uptime, timeouts: timeouts)
            put(session, changes: &changes)
        case .clearEvents:
            for key in order {
                guard var session = sessions[key] else { continue }
                session.recent.removeAll()
                session.unread.removeAll()
                session.children = session.children.filter { $0.value.state.isRunning }
                if session.gcDeadline == nil { session.scheduleGC(at: now.uptime, timeouts: timeouts) }
                changes.savePins = changes.savePins || session.isPinned
                put(session, changes: &changes)
            }
        case .remove(let key):
            remove(key, changes: &changes)
        case let .pin(key, pinned):
            guard var session = sessions[key] else { break }
            session.isPinned = pinned
            session.scheduleGC(at: now.uptime, timeouts: timeouts)
            changes.savePins = true
            put(session, changes: &changes)
        }
    }

    mutating func restore(_ records: [SessionRecord]) -> SessionChanges {
        var changes = SessionChanges()
        for record in records {
            let key = record.key
            approvalSequence = max(approvalSequence, record.recent.compactMap(\.approvalId).max() ?? 0)
            if var live = sessions[key] {
                live.isPinned = true
                live.cwd = live.cwd ?? record.cwd
                live.gcDeadline = nil
                put(live, changes: &changes)
            } else {
                put(record, changes: &changes)
            }
        }
        return changes
    }

    mutating func put(_ session: SessionRecord, changes: inout SessionChanges, immediate: Bool = true) {
        if sessions.updateValue(session, forKey: session.key) == nil { order.append(session.key) }
        changes.touched.insert(session.key)
        changes.immediate = changes.immediate || immediate
    }

    mutating func remove(_ key: String, changes: inout SessionChanges) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        order.removeAll { $0 == key }
        routes = routes.filter { $0.key != key && $0.value.parent.key != key }
        changes.removed.insert(key)
        changes.immediate = true
        changes.savePins = changes.savePins || session.isPinned
    }

    /// Some providers send only a child start, or never report an internal thread's end.
    /// Two batches of recent IDs cover late events. Never evict a live relationship.
    mutating func remember(_ route: ChildRoute, for key: String) {
        if recentRoutes.count >= Self.hintWindow {
            routes = routes.filter { id, route in
                recentRoutes.contains(id) || sessions[route.parent.key]?.children[route.id] != nil
            }
            recentRoutes.removeAll(keepingCapacity: true)
        }
        recentRoutes.insert(key)
        routes[key] = route
    }

    mutating func nextApprovalID() -> Int {
        approvalSequence = approvalSequence == Int.max ? 1 : approvalSequence + 1
        return approvalSequence
    }

    private mutating func expire(_ key: String, at now: SessionTime, changes: inout SessionChanges) {
        guard var session = sessions[key], let due = session.nextDeadline, due <= now.uptime else { return }
        let wasActive = session.active
        if let deadline = session.errorDeadline, deadline <= now.uptime { session.errorDeadline = nil }
        if let deadline = session.denialDeadline, deadline <= now.uptime { session.denialDeadline = nil }
        if let deadline = session.doneDeadline, deadline <= now.uptime { session.doneDeadline = nil }
        if let deadline = session.activityDeadline, deadline <= now.uptime {
            session.turn.activity = nil
            session.turn.toolEvent = nil
            session.activityDeadline = nil
        }
        var expiredChild = false
        for (id, task) in session.children {
            guard let deadline = task.deadline, deadline <= now.uptime else { continue }
            session.children[id]?.finish(at: now.timestamp)
            expiredChild = true
        }
        if expiredChild {
            session.lastEventAt = now.timestamp
            session.reconcileChildren(wasActive: wasActive, at: now.timestamp, now: now.uptime, timeouts: timeouts)
        }
        if session.status == .idle {
            if session.turn.end == nil {
                session.turn.suspendedStartedAt = session.turn.startedAt ?? session.turn.suspendedStartedAt
            } else {
                session.turn.suspendedStartedAt = nil
            }
            session.turn.startedAt = nil
        }
        if let deadline = session.gcDeadline, deadline <= now.uptime {
            if session.status == .idle, !session.isPinned, session.unread.isEmpty {
                remove(key, changes: &changes)
                return
            }
            session.scheduleGC(at: now.uptime, timeouts: timeouts)
        }
        changes.savePins = session.isPinned
        put(session, changes: &changes)
    }
}
