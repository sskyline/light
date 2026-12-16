import Foundation
import SQLite3

public enum DesktopDestinationLookup {
    public static func lookup(
        agent: AgentId,
        id: String,
        refresh: Bool,
        codexDatabase: String = (AgentConfigPaths.resolve().codexDir as NSString).appendingPathComponent("state_5.sqlite"),
        claudeLookup: ClaudeDesktopLookup = ClaudeDesktopLookup()
    ) -> JumpTarget? {
        guard Validation.isSessionUUID(id) else { return nil }
        if agent == .claudeCode {
            if let localId = claudeLookup.findLocalSessionId(cliId: id, refresh: refresh) {
                return .claudeDesktop(id: localId)
            }
            return nil
        }
        if agent == .codex {
            if readCodexOriginator(databasePath: codexDatabase, threadId: id.lowercased()) == "Codex Desktop" {
                return .codex(id: id)
            }
        }
        return nil
    }

    public static func readCodexOriginator(databasePath: String, threadId: String) -> String? {
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let sql = "SELECT originator FROM threads WHERE id = ?1 LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            return String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}
