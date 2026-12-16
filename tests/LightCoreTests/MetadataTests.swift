import Foundation
import SQLite3
@testable import LightCore

enum MetadataTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Metadata.codexSharesIndexAndInvalidatesChanges", codexSharesIndexAndInvalidatesChanges),
        ("Metadata.schemaUpdatesAndRootCycles", schemaUpdatesAndRootCycles),
        ("Metadata.claudeCachesTitleMisses", claudeCachesTitleMisses)
    ]

    private static func withHome(_ test: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("light-metadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try test(home)
    }

    private static func codexSharesIndexAndInvalidatesChanges() throws {
        try withHome { home in
            let url = home.appendingPathComponent("session_index.jsonl")
            let ids = (0..<20).map { _ in UUID().uuidString.lowercased() }
            let first = ids[0]
            let entries = ids.map { #"{"id":"\#($0)","thread_name":"initial"}"# }.joined(separator: "\n")
            try entries.write(to: url, atomically: true, encoding: .utf8)
            var reader = CodexThreadReader(home: home.path)
            let hidden = reader.read(ids: ids, includeTitles: false)
            try expectEqual(hidden.count, 20)
            try expectEqual(reader.titles.scans, 0)
            let result = reader.read(ids: ids, includeTitles: true)
            try expectEqual(Set(result.values.compactMap(\.title)), ["initial"])
            for id in ids { _ = reader.read(ids: [id], includeTitles: true) }
            try expectEqual(reader.titles.scans, 1)
            let renamed = #"{"id":"\#(first)","thread_name":"renamed"}"#
            let fd = try FileHandle(forWritingTo: url)
            try fd.seekToEnd()
            try fd.write(contentsOf: Data("\n\(renamed)\n{partial".utf8))
            try fd.close()
            try expectEqual(reader.read(ids: ids, includeTitles: true)[first]?.title, "renamed")
            try expectEqual(reader.titles.scans, 2)
            try entries.write(to: url, atomically: true, encoding: .utf8)
            try expectEqual(reader.read(ids: ids, includeTitles: true)[first]?.title, "initial")
            try expectEqual(reader.titles.scans, 3)
            try FileManager.default.removeItem(at: url)
            try expect(reader.read(ids: ids, includeTitles: true)[first]?.title == nil)
        }
    }

    private static func schemaUpdatesAndRootCycles() throws {
        try withHome { home in
            let id = UUID().uuidString.lowercased()
            let other = UUID().uuidString.lowercased()
            var db: OpaquePointer?
            try expectEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let setup = """
            CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT);
            INSERT INTO threads VALUES ('\(id)', 'Root'), ('\(other)', 'Child');
            """
            try expectEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
            var reader = CodexThreadReader(home: home.path)
            try expectEqual(reader.read(ids: [id, other], includeTitles: false)[id]?.kind, .root)
            try expectEqual(reader.read(ids: [id], includeTitles: false)[id]?.title, "Root")
            try expectEqual(reader.schemaReads, 1)
            let migration = """
            ALTER TABLE threads ADD COLUMN attached_thread_parent_id TEXT;
            UPDATE threads SET attached_thread_parent_id = '\(id)' WHERE id = '\(other)';
            """
            try expectEqual(sqlite3_exec(db, migration, nil, nil, nil), SQLITE_OK)
            try expectEqual(reader.read(ids: [id, other], includeTitles: false)[other]?.kind, .subagent(rootParentId: id, name: nil))
            try expectEqual(reader.schemaReads, 2)
            let cycle = "UPDATE threads SET attached_thread_parent_id = '\(other)' WHERE id = '\(id)'"
            try expectEqual(sqlite3_exec(db, cycle, nil, nil, nil), SQLITE_OK)
            let recovered = reader.read(ids: [id, other], includeTitles: false)
            try expect(recovered.values.allSatisfy { $0.kind == .root })
        }
    }

    private static func claudeCachesTitleMisses() throws {
        try withHome { home in
            let project = home.appendingPathComponent("projects/one")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let id = UUID().uuidString.lowercased()
            let file = project.appendingPathComponent("\(id).jsonl")
            try Data("{}".utf8).write(to: file)
            var reader = ClaudeTitleReader(home: home.path)
            for _ in 0..<3 { try expect(reader.read(ids: [id]).isEmpty) }
            try expectEqual(reader.scans, 1)
            try #"{"type":"ai-title","sessionId":"\#(id)","aiTitle":"Now available"}"#.write(to: file, atomically: true, encoding: .utf8)
            try expectEqual(reader.read(ids: [id])[id], "Now available")
            try expectEqual(reader.scans, 2)
        }
    }
}
