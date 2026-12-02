import Foundation
import LightCore
import SQLite3

enum SessionGroupTests {
    static let allTests = [
        ("SessionGroup.antigravityQuoteLookup", quoteLookup),
        ("SessionGroup.childrenAndOrdering", childrenAndOrdering)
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
            INSERT INTO conversation_summaries VALUES ('\(root)', '主对话', '');
            INSERT INTO conversation_parents VALUES ('\(child)', '\(root)');
            INSERT INTO conversations_fts VALUES ('\(child)', -1, '', 'Meaning of Quote Symbol');
            INSERT INTO conversations_fts VALUES ('\(child)', 0, '@[Quote]  指什么', '');
            """
        try expectEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        let quote = AntigravityConversationInfo.read(sessionID: child, geminiHome: home.path)
        try expectEqual(quote.parentID, root)
        try expectEqual(quote.title, "指什么")
        try expect(quote.isQuote && quote.relationshipKnown)
        let parent = AntigravityConversationInfo.read(sessionID: root, geminiHome: home.path)
        try expectEqual(parent.title, "主对话")
        try expect(parent.parentID == nil && parent.relationshipKnown)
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
