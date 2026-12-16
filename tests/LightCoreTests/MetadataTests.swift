import Foundation
import SQLite3
@testable import LightCore

enum MetadataTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Metadata.codexSharesIndexAndInvalidatesChanges", codexSharesIndexAndInvalidatesChanges),
        ("Metadata.schemaUpdatesAndRootCycles", schemaUpdatesAndRootCycles),
        ("Metadata.claudeCachesTitleMisses", claudeCachesTitleMisses),
        ("Metadata.relationshipsWorkWithoutUI", relationshipsWorkWithoutUI),
        ("Metadata.lateResultsCannotReplaceNewSessions", lateResultsCannotReplaceNewSessions),
        ("Metadata.batchPriorityAndBackoff", batchPriorityAndBackoff),
        ("Metadata.pendingVisibilityAndAlerts", pendingVisibilityAndAlerts)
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

    private static func relationshipsWorkWithoutUI() throws {
        try withHome { home in
            let parent = UUID().uuidString.lowercased()
            let child = UUID().uuidString.lowercased()
            let other = UUID().uuidString.lowercased()
            let key = "codex::" + parent
            var db: OpaquePointer?
            try expectEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let setup = """
            CREATE TABLE threads (id TEXT PRIMARY KEY, attached_thread_parent_id TEXT, agent_nickname TEXT, source TEXT);
            INSERT INTO threads VALUES
              ('\(parent)', NULL, NULL, 'cli'),
              ('\(child)', '\(parent)', 'Euler', NULL),
              ('\(other)', NULL, NULL, '{"subagent":"review"}');
            """
            try expectEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
            let index = #"{"id":"\#(parent)","thread_name":"local-only-title"}"#
            try Data(index.utf8).write(to: home.appendingPathComponent("session_index.jsonl"))
            let paths = AgentConfigPaths.resolve(homeDir: home.path, env: ["CODEX_HOME": home.path])
            let store = StateStore()
            store.startMetadata(paths: paths)
            defer { store.stopMetadata() }
            for id in [parent, child, other] {
                store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id))
            }
            func eventually(_ matches: (AppStateSnapshot) -> Bool) throws -> AppStateSnapshot {
                let deadline = ProcessInfo.processInfo.systemUptime + 3
                repeat {
                    let state = store.getState()
                    if matches(state) { return state }
                    Thread.sleep(forTimeInterval: 0.005)
                } while ProcessInfo.processInfo.systemUptime < deadline
                throw TestFailure(message: "Timed out waiting for the metadata queue")
            }
            let hidden = try eventually { $0.sessions.map(\.key) == [key] && $0.sessions[0].activeSubagentCount == 1 }
            try expectEqual(hidden.sessions[0].subagents?.first?.name, "Euler")
            try expectEqual(SessionList(hidden).activeAgents, [.codex])
            try expect(hidden.metadata[key]?.title == nil)
            store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: other))
            try expectEqual(store.getState().sessions.count, 1)
            store.setPanelTitlesVisible(true)
            let visible = try eventually { $0.metadata[key]?.title == "local-only-title" }
            try expectEqual(SessionList(visible).title(for: visible.sessions[0]), "local-only-title")
            let json = try JSONEncoder().encode(visible)
            try expect(!String(decoding: json, as: UTF8.self).contains("local-only-title"))
            try expectEqual(try JSONDecoder().decode(AppStateSnapshot.self, from: json).sessions, visible.sessions)
        }
    }

    private static func row(_ agent: AgentId = .codex) -> SessionRecord {
        var row = SessionRecord(identity: SessionIdentity(agent: agent, rawID: UUID().uuidString), lastEventAt: "now")
        row.turn.activity = .working
        return row
    }

    private static func lateResultsCannotReplaceNewSessions() throws {
        var service = SessionMetadataService()
        let record = row()
        let now = Date(timeIntervalSince1970: 100)
        service.observe(record)
        let old = service.plan(at: now).queries
        service.remove(record.key)
        service.observe(record)
        let late = SessionMetadata(title: "wrong", relationship: .internalThread)
        let ignored = service.complete(old, with: [record.key: late], at: now)
        try expect(ignored.actions.isEmpty && !ignored.changed)
        try expectEqual(service.values[record.key], SessionMetadata(relationship: .pending))
        try expect(old.first?.ticket != service.plan(at: now).queries.first?.ticket)
    }

    private static func batchPriorityAndBackoff() throws {
        var service = SessionMetadataService()
        let now = Date(timeIntervalSince1970: 999)
        let claude = row(.claudeCode)
        service.observe(claude)
        try expect(service.plan(at: now).queries.isEmpty)
        service.showTitles(true, at: now)
        for _ in 0..<33 { service.observe(row()) }
        for count in [32, 1] {
            let batch = service.plan(at: now).queries
            try expectEqual(batch.count, count)
            try expect(batch.allSatisfy { !$0.includeTitles && $0.identity.agent == .codex })
            let roots = Dictionary(uniqueKeysWithValues: batch.map { ($0.identity.key, SessionMetadata(relationship: .root)) })
            _ = service.complete(batch, with: roots, at: now)
        }
        let titles = service.plan(at: now).queries
        try expectEqual(titles.count, 32)
        try expect(titles.allSatisfy(\.includeTitles))
        let query = try require(titles.first)
        try expectEqual(query.identity.key, claude.key)
        for key in Array(service.values.keys) where key != claude.key { service.remove(key) }
        _ = service.complete([query], with: [:], at: now)
        try expect(service.plan(at: now).queries.isEmpty)
        try expectEqual(service.plan(at: now).retryAt, now.addingTimeInterval(5))
        let next = now.addingTimeInterval(5)
        let retry = service.plan(at: next).queries
        try expectEqual(retry.count, 1)
        _ = service.complete(retry, with: [:], at: next)
        try expectEqual(service.plan(at: next).retryAt, next.addingTimeInterval(10))
        service.showTitles(false, at: next)
        try expect(service.plan(at: next).retryAt == nil)
    }

    private static func pendingVisibilityAndAlerts() throws {
        var service = SessionMetadataService()
        var record = row()
        service.observe(record)
        func list() -> SessionList {
            var snapshot = AppStateSnapshot(sessions: [record.snapshot()])
            snapshot.metadata = service.values
            return SessionList(snapshot)
        }
        try expect(list().active.isEmpty && list().groups.isEmpty)
        record.turn.activity = .waiting
        try expectEqual(list().active.first?.status, .waiting)
        record.turn.activity = .working
        try expect(service.revealPending())
        try expectEqual(list().activeAgents, [.codex])
        try expectEqual(list().groups.count, 1)
        try expect(!service.revealPending())
    }
}
