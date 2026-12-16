import Foundation
import SQLite3

/// Local hierarchy metadata for Codex threads read from `state_5.sqlite`.
public struct CodexThreadInfo: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case root
        case subagent(rootParentId: String, name: String?)
        case internalOther
    }

    public var title: String?
    public var kind: Kind
    public var relationshipKnown: Bool

    public init(title: String? = nil, kind: Kind = .root, relationshipKnown: Bool = false) {
        self.title = title
        self.kind = kind
        self.relationshipKnown = relationshipKnown
    }

    public static func read(
        threadId: String,
        codexHome: String = AgentConfigPaths.resolve().codexDir
    ) -> Self {
        var reader = CodexThreadReader(home: codexHome)
        return reader.read(ids: [threadId], includeTitles: true)[threadId.lowercased()] ?? Self()
    }
}

struct CodexThreadReader {
    let home: String
    private(set) var titles = CodexTitleIndex()
    private var schema: (file: UInt64, version: Int32, selectList: String)?
    private(set) var schemaReads = 0

    init(home: String) { self.home = home }

    mutating func read(ids: [String], includeTitles: Bool) -> [String: CodexThreadInfo] {
        let valid = Set(ids.filter(Validation.isSessionUUID).map { $0.lowercased() })
        guard !valid.isEmpty else { return [:] }
        let names = includeTitles ? titles.read(home: home) : [:]
        var results = Dictionary(uniqueKeysWithValues: valid.map { ($0, CodexThreadInfo(title: names[$0])) })
        let path = (home as NSString).appendingPathComponent("state_5.sqlite")
        guard let file = FileRevision(path: path) else { return results }
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db = connection else { return results }
        sqlite3_busy_timeout(db, 150)
        guard let fields = selectList(db: db, file: file.inode) else { return results }

        // Keep the primary-key lookup indexable. Reuse the statement and ancestors across the batch.
        let sql = "SELECT \(fields) FROM threads WHERE id IN (?1, ?2) LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else { return results }
        defer { sqlite3_finalize(stmt) }
        var rows: [String: ThreadRow] = [:]
        var missing = Set<String>()
        func readRow(_ id: String) -> ThreadRow? {
            if let existing = rows[id] { return existing }
            if missing.contains(id) { return nil }
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, id.uppercased(), -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                missing.insert(id)
                return nil
            }
            func col(_ idx: Int32) -> String? {
                guard let ptr = sqlite3_column_text(stmt, idx) else { return nil }
                let s = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                return s.isEmpty ? nil : s
            }
            let row = ThreadRow(
                source: col(0),
                attachedParentId: col(1),
                nickname: col(2),
                role: col(3),
                path: col(4),
                title: col(5)
            )
            rows[id] = row
            return row
        }

        for id in valid {
            guard let row = readRow(id) else { continue }
            let parsed = Self.parseParentAndMeta(row)
            let kind: CodexThreadInfo.Kind
            if let parent = parsed.parentId, parent != id {
                var root = parent
                var visited: Set<String> = [id, parent]
                var cycle = false
                for _ in 0..<8 {
                    guard let ancestor = readRow(root), let next = Self.parseParentAndMeta(ancestor).parentId else { break }
                    guard visited.insert(next).inserted else { cycle = true; break }
                    root = next
                }
                kind = cycle ? .root : .subagent(rootParentId: root, name: parsed.name)
            } else {
                kind = parsed.isInternalOther ? .internalOther : .root
            }
            results[id] = CodexThreadInfo(title: names[id] ?? row.title, kind: kind, relationshipKnown: true)
        }
        return results
    }

    private mutating func selectList(db: OpaquePointer, file: UInt64) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA schema_version", -1, &stmt, nil) == SQLITE_OK, let versionStmt = stmt else { return nil }
        defer { sqlite3_finalize(versionStmt) }
        guard sqlite3_step(versionStmt) == SQLITE_ROW else { return nil }
        let version = sqlite3_column_int(versionStmt, 0)
        if let schema, schema.file == file, schema.version == version { return schema.selectList }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(threads)", -1, &stmt, nil) == SQLITE_OK, let columnsStmt = stmt else { return nil }
        defer { sqlite3_finalize(columnsStmt) }
        schemaReads += 1
        var columns = Set<String>()
        while sqlite3_step(columnsStmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(columnsStmt, 1) { columns.insert(String(cString: ptr)) }
        }
        guard columns.contains("id") else { return nil }
        let wanted = ["source", "attached_thread_parent_id", "agent_nickname", "agent_role", "agent_path", "title"]
        let selectList = wanted.map { columns.contains($0) ? $0 : "NULL AS \($0)" }.joined(separator: ", ")
        schema = (file, version, selectList)
        return selectList
    }

    private struct ThreadRow {
        var source: String?
        var attachedParentId: String?
        var nickname: String?
        var role: String?
        var path: String?
        var title: String?
    }

    private static func parseParentAndMeta(_ row: ThreadRow) -> (parentId: String?, isInternalOther: Bool, name: String?) {
        var parentId: String?
        var isInternalOther = false
        var nickname = row.nickname
        var role = row.role
        var path = row.path

        if let source = row.source,
           let data = source.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let subagent = obj["subagent"] as? [String: Any] {
                if let spawn = subagent["thread_spawn"] as? [String: Any] {
                    if let pid = (spawn["parent_thread_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pid.isEmpty {
                        parentId = pid
                    }
                    if nickname == nil, let n = spawn["agent_nickname"] as? String { nickname = n }
                    if role == nil, let r = spawn["agent_role"] as? String { role = r }
                    if path == nil, let p = spawn["agent_path"] as? String { path = p }
                } else if subagent["other"] != nil {
                    isInternalOther = true
                }
            } else if obj["subagent"] is String {
                // Externally-tagged unit variants such as {"subagent": "review"} or {"subagent": "compact"}.
                isInternalOther = true
            }
        }
        if parentId == nil {
            parentId = row.attachedParentId
        }
        if let pid = parentId?.trimmingCharacters(in: .whitespacesAndNewlines), Validation.isSessionUUID(pid) {
            parentId = pid.lowercased()
        } else {
            parentId = nil
        }
        let leaf = path?
            .split(separator: "/")
            .last
            .map(String.init)
        let name = Validation.sanitizeSubagentName(nickname)
            ?? Validation.sanitizeSubagentName(role)
            ?? Validation.sanitizeSubagentName(leaf)
        return (parentId, isInternalOther, name)
    }
}
