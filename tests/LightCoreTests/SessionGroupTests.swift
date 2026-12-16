import Foundation
import LightCore
import SQLite3

enum SessionGroupTests {
    @MainActor static let allTests: [LightTest] = [
        ("SessionGroup.antigravityQuoteLookup", quoteLookup),
        ("SessionGroup.childrenAndOrdering", childrenAndOrdering),
        ("SessionGroup.activityTimeLabels", activityTimeLabels),
        ("SessionGroup.selectionAndClockPolicy", selectionAndClockPolicy),
        ("SessionGroup.timestampCompatibility", timestampCompatibility),
        ("SessionGroup.identifiesOnlyMatchingTitles", identifiesOnlyMatchingTitles)
    ]

    static func quoteLookup() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("antigravity")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let root = UUID().uuidString.lowercased()
        let child = UUID().uuidString.lowercased()
        let path = dir.appendingPathComponent("conversation_summaries.db").path
        try expect(!AntigravityConversationInfo.read(sessionID: child, geminiHome: home.path).relationshipKnown)
        try expect(!FileManager.default.fileExists(atPath: path))

        var db: OpaquePointer?
        try expectEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
            CREATE TABLE conversation_parents (conversation_id TEXT PRIMARY KEY, parent_id TEXT);
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, parent_conversation_id TEXT);
            CREATE VIRTUAL TABLE conversations_fts USING fts5(conversation_id UNINDEXED, chunk_index UNINDEXED, user_body, title);
            INSERT INTO conversation_summaries VALUES ('\(root)', '主对话', NULL);
            INSERT INTO conversation_parents VALUES ('\(child)', '\(root)');
            INSERT INTO conversations_fts VALUES ('\(child)', -1, '', 'Meaning of Quote Symbol');
            INSERT INTO conversations_fts VALUES ('\(child)', 0, '@[Quote]  指什么', '');
            """
        try expectEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        let quote = AntigravityConversationInfo.read(sessionID: child, geminiHome: home.path)
        try expectEqual(quote.parentID, root)
        try expectEqual(quote.title, "指什么")
        try expect(quote.isQuote && quote.relationshipKnown)
        let missing = AntigravityConversationInfo.read(sessionID: UUID().uuidString, geminiHome: home.path)
        try expect(!missing.relationshipKnown)
        let parent = AntigravityConversationInfo.read(sessionID: root, geminiHome: home.path)
        try expectEqual(parent.title, "主对话")
        try expect(parent.parentID == nil && parent.relationshipKnown)
    }

    static func selectionAndClockPolicy() throws {
        let time = "2026-12-02T06:25:00Z"
        let idle = SessionState(key: "idle", agent: .codex, sessionId: "idle", status: .idle, pinned: true, lastEventAt: time)
        let work = SessionState(key: "work", agent: .codex, sessionId: "work", status: .working, lastEventAt: time, startedAt: time)
        let error = SessionState(key: "error", agent: .codex, sessionId: "error", status: .error, lastEventAt: time)
        let quiet = SessionList(AppStateSnapshot(sessions: [idle]))
        try expect(quiet.clockInterval(sessionsVisible: false, showIdle: true) == nil)
        try expect(quiet.clockInterval(sessionsVisible: true, showIdle: false) == nil)
        try expectEqual(quiet.clockInterval(sessionsVisible: true, showIdle: true), 30)
        let busy = SessionList(AppStateSnapshot(sessions: [work, idle]))
        try expectEqual(busy.clockInterval(sessionsVisible: false, showIdle: false), 1)
        let alert = SessionList(AppStateSnapshot(sessions: [error, work, idle]))
        try expect(alert.clockInterval(sessionsVisible: false, showIdle: true) == nil)
        try expectEqual(alert.clockInterval(sessionsVisible: true, showIdle: false), 1)
        try expectEqual(alert.activeGroups.map(\.id), ["error", "work"])
        try expectEqual(alert.idleGroups.map(\.id), ["idle"])
        try expectEqual(SessionSelection.automatic.expandedKey(in: alert, showIdle: true), "error")
        try expectEqual(SessionSelection.selected("idle").expandedKey(in: alert, showIdle: true), "idle")
        try expectEqual(SessionSelection.selected("idle").expandedKey(in: alert, showIdle: false), "error")
        try expectEqual(SessionSelection.selected("gone").expandedKey(in: busy, showIdle: true), "work")
        try expect(SessionSelection.collapsed.expandedKey(in: busy, showIdle: true) == nil)
    }

    static func identifiesOnlyMatchingTitles() throws {
        func row(_ id: String, title: String?, agent: AgentId = .codex) -> SessionState {
            SessionState(key: agent.rawValue + "::" + id, agent: agent, sessionId: Validation.shortSessionId(id),
                         status: .working, lastPrompt: title, lastEventAt: "2026-12-02T06:25:00Z")
        }
        let a = row("11111111-1111-1111-1111-11111111abcd", title: "Refactor")
        let b = row("11111111-1111-1111-1111-11111122abcd", title: "refactor")
        let c = row("11111111-1111-1111-1111-11111133abcd", title: "Refactor", agent: .claudeCode)
        let other = row("different", title: "Release")
        let expected = [a.key: "11abcd", b.key: "22abcd"]
        try expectEqual(SessionList(AppStateSnapshot(sessions: [a, b, c, other])).duplicateLabels(), expected)
        try expectEqual(SessionList(AppStateSnapshot(sessions: [other, b, a, c])).duplicateLabels(), expected)
        try expect(SessionList(AppStateSnapshot(sessions: [a, c])).duplicateLabels().isEmpty)
        let opaque = [row("one", title: nil), row("two", title: nil)]
        try expectEqual(Set(SessionList(AppStateSnapshot(sessions: opaque)).duplicateLabels().values), ["1", "2"])
    }

    static func timestampCompatibility() throws {
        let base = try require(ISO8601Date.parse("2026-12-02T06:26:23Z"))
        try expectEqual(ISO8601Date.parse("2026-12-02T14:26:23+08:00"), base)
        try expectEqual(ISO8601Date.parse("2026-12-02T01:26:23.000-05:00"), base)
        let precise = try require(ISO8601Date.parse("2026-12-02T06:26:23.123456Z"))
        try expect(abs(precise.timeIntervalSince(base) - 0.123456) < 0.001)
        try expect(ISO8601Date.parse("invalid timestamp") == nil)
        for i in 0..<64 {
            let date = base.addingTimeInterval(Double(i) / 64)
            let decoded = try require(ISO8601Date.parse(ISO8601Date.string(from: date)))
            try expect(abs(decoded.timeIntervalSince(date)) < 0.001)
        }
    }

    static func activityTimeLabels() throws {
        let start = "2026-12-02T06:25:00Z"
        let end = "2026-12-02T06:26:00Z"
        let now = try require(ISO8601Date.parse("2026-12-02T06:26:23Z"))
        var root = SessionState(key: "root", agent: .antigravity, sessionId: "root", status: .idle,
                                lastEventAt: start)
        var child = SessionState(key: "child", agent: .antigravity, sessionId: "child", status: .working,
                                 lastEventAt: end, startedAt: start)
        func label() throws -> String {
            let group = try require(SessionGroup.make(from: [root, child], parentKeys: ["child": "root"]).first)
            try expectEqual(group.activity.key, "child")
            return TimeFormatting.panelLabel(for: group.activity, now: now)
        }
        for status in [AgentStatus.working, .waiting, .done, .error, .autoApprovalFailed] {
            root.status = status
            child.status = status
            let expected = status == .working || status == .waiting ? "1m 23s" : ""
            try expectEqual(try label(), expected)
        }
        root.status = .idle
        child.status = .idle
        for (kind, expected) in [(TurnEnd.Kind.interrupt, "刚刚中断"), (.error, "刚刚出错")] {
            child.turnEnd = TurnEnd(type: kind, timestamp: end)
            try expectEqual(try label(), expected)
        }
    }

    static func childrenAndOrdering() throws {
        func session(_ id: String, _ time: String, _ status: AgentStatus = .idle) -> SessionState {
            SessionState(key: id, agent: .antigravity, sessionId: id, status: status, lastEventAt: time)
        }
        let root = session("root", "2026-12-02T14:25:00+08:00")
        var child = session("child", "2026-12-02T06:34:00Z")
        let peer = session("peer", "2026-12-02T06:30:00Z")
        let links = ["child": "root"]
        let idle = SessionGroup.make(from: [peer, root, child], parentKeys: links)
        try expectEqual(idle.map(\.id), ["root", "peer"])
        try expectEqual(idle[0].latest.key, child.key)
        try expectEqual(idle[0].children, [child])
        child.status = .working
        let active = SessionGroup.make(from: [child, peer, root], parentKeys: links)
        try expectEqual(active[0].root, root)
        try expectEqual(active[0].activity, child)
        let orphan = SessionGroup.make(from: [child], parentKeys: links)
        try expectEqual(orphan[0].root, child)
        let nested = SessionGroup.make(from: [child, root, peer], parentKeys: ["child": "peer", "peer": "root"])
        try expectEqual(nested.map(\.id), ["root"])
        try expectEqual(nested[0].children.map(\.key), ["child", "peer"])
        let cycle = SessionGroup.make(from: [child, root], parentKeys: ["child": "root", "root": "child"])
        try expectEqual(Set(cycle.map(\.id)), Set(["child", "root"]))
    }
}
