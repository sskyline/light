import Foundation
import SQLite3
@testable import LightCore

enum SubagentTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Subagent.claudeLifecycleAndBackgroundKeepAlive", claudeLifecycleAndBackgroundKeepAlive),
        ("Subagent.failurePenetrationAndLingerFallback", failurePenetrationAndLingerFallback),
        ("Subagent.watchdogPreventsStuckWorking", watchdogPreventsStuckWorking),
        ("Subagent.nextTurnPrunesCompletedAndPreservesRunning", nextTurnPrunesCompletedAndPreservesRunning),
        ("Subagent.codexHierarchyAndLateBindingAdoption", codexHierarchyAndLateBindingAdoption),
        ("Subagent.orphanCreatesParentShell", orphanCreatesParentShell),
        ("Subagent.firstChildSessionStartDoesNotDuplicateParent", firstChildSessionStartDoesNotDuplicateParent),
        ("Subagent.multiHopExplicitParentFlattensToRoot", multiHopExplicitParentFlattensToRoot),
        ("Subagent.codexHookIgnoresToolPayloadAgentIds", codexHookIgnoresToolPayloadAgentIds),
        ("Subagent.internalHandbackPreservesPromptAndCompletedSubagents", internalHandbackPreservesPromptAndCompletedSubagents),
        ("Subagent.lateResultAfterFailureAndPhantomNotification", lateResultAfterFailureAndPhantomNotification),
        ("Subagent.mainWaitingTimeoutPreservesHealthySubagents", mainWaitingTimeoutPreservesHealthySubagents),
        ("Subagent.codexUnitVariantAndFallbackKeys", codexUnitVariantAndFallbackKeys),
        ("Subagent.capAndPinnedExclusion", capAndPinnedExclusion),
        ("Subagent.claudeHookCliEndToEnd", claudeHookCliEndToEnd),
    ]

    static func claudeLifecycleAndBackgroundKeepAlive() throws {
        let store = StateStore()
        let sid = "11111111-aaaa-bbbb-cccc-000000000001"
        let t0 = Date()
        func ts(_ offset: TimeInterval) -> String { ISO8601Date.string(from: t0.addingTimeInterval(offset)) }

        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .userPrompt,
            sessionId: sid,
            message: "Refactor architecture",
            timestamp: ts(0)
        ))

        // Start two concurrent subagents
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .subagentStart,
            sessionId: sid,
            subagentId: "agent-1",
            subagentName: "Explore",
            timestamp: ts(1)
        ))
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .subagentStart,
            sessionId: sid,
            subagentId: "agent-2",
            subagentName: "code-review",
            timestamp: ts(2)
        ))

        // Heavy subagent tool traffic must NOT pollute main recent or main currentTool
        for i in 0..<40 {
            _ = store.ingest(RawIncomingEvent(
                agent: .claudeCode,
                type: .toolUse,
                sessionId: sid,
                subagentId: "agent-1",
                subagentName: "Explore",
                tool: "Read",
                message: "Read: /repo/Sources/StateStore.swift",
                timestamp: ts(3 + Double(i) * 0.1)
            ))
        }

        var session = try require(store.getState().sessions.first)
        try expectEqual(store.getState().sessions.count, 1)
        try expectEqual(session.status, .working)
        try expectEqual(session.activeSubagentCount, 2)
        try expectEqual(session.currentTool, nil)
        try expectEqual(session.recent.map(\.type), [.userPrompt])
        let explore = try require(session.subagents?.first(where: { $0.id == "agent-1" }))
        try expectEqual(explore.name, "Explore")
        try expectEqual(explore.currentAction, "读取文件 · StateStore.swift")

        // Main session stops while both subagents are still running -> stays .working!
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .stop,
            sessionId: sid,
            timestamp: ts(10)
        ))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .working)
        try expectEqual(session.turnEnd, nil)
        try expectEqual(session.startedAt, ts(0))

        // First subagent finishes -> main still .working
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .subagentStop,
            sessionId: sid,
            subagentId: "agent-1",
            timestamp: ts(12)
        ))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .working)
        try expectEqual(session.activeSubagentCount, 1)

        // Late out-of-order tool_result within 2s after subagent_stop must not revive agent-1
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .toolResult,
            sessionId: sid,
            subagentId: "agent-1",
            tool: "Read",
            timestamp: ts(12.5)
        ))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.first(where: { $0.id == "agent-1" })?.status, .done)
        try expectEqual(session.activeSubagentCount, 1)

        // Second subagent finishes -> main now transitions to .done
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .subagentStop,
            sessionId: sid,
            subagentId: "agent-2",
            timestamp: ts(15)
        ))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .done)
        try expectEqual(session.turnEnd?.type, .stop)
        try expectEqual(session.activeSubagentCount, 0)
    }

    static func failurePenetrationAndLingerFallback() throws {
        let store = StateStore(timeouts: StateStore.Timeouts(
            doneLingerSeconds: 0.2,
            errorLingerSeconds: 0.15,
            staleWorkingSeconds: 2.0,
            staleWaitingSeconds: 0.15,
            subagentStaleWorkingSeconds: 2.0,
            idleGCSeconds: 10.0
        ))
        let sid = "11111111-aaaa-bbbb-cccc-000000000002"
        let now = Date()

        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, timestamp: ISO8601Date.string(from: now)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "a1", subagentName: "Explore", timestamp: ISO8601Date.string(from: now)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "a2", subagentName: "reviewer", timestamp: ISO8601Date.string(from: now)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .stop, sessionId: sid, timestamp: ISO8601Date.string(from: now)))

        // Subagent a2 hits autoApprovalFailed -> penetrates to parent & unreadApprovals
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .autoApprovalFailed,
            sessionId: sid,
            subagentId: "a2",
            subagentName: "reviewer",
            message: "Bash denied by policy",
            timestamp: ISO8601Date.string(from: now)
        ))

        var session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .autoApprovalFailed)
        try expectEqual(session.unreadApprovals?.count, 1)
        try expectEqual(session.unreadApprovals?.first?.message, "[reviewer] Bash denied by policy")

        // After approval linger expires, a1 is still running so parent falls back to .working (not .idle)
        Thread.sleep(forTimeInterval: 0.28)
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .working)
        try expectEqual(session.activeSubagentCount, 1)

        // Subagent a1 hits error -> parent becomes .error, then falls back to .idle since no running subagents remain
        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .error,
            sessionId: sid,
            subagentId: "a1",
            subagentName: "Explore",
            message: "Worker crashed",
            timestamp: ISO8601Date.string(from: Date())
        ))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .error)
        try expect(session.recent.contains { $0.type == .error && $0.message == "[Explore] Worker crashed" })

        Thread.sleep(forTimeInterval: 0.28)
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .idle)
    }

    static func watchdogPreventsStuckWorking() throws {
        let store = StateStore(timeouts: StateStore.Timeouts(
            doneLingerSeconds: 0.12,
            errorLingerSeconds: 0.12,
            staleWorkingSeconds: 2.0,
            staleWaitingSeconds: 0.12,
            subagentStaleWorkingSeconds: 0.15,
            idleGCSeconds: 10.0
        ))
        let sid = "11111111-aaaa-bbbb-cccc-000000000003"
        let ts = ISO8601Date.nowString()

        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, timestamp: ts))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "ghost", subagentName: "Explore", timestamp: ts))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .stop, sessionId: sid, timestamp: ts))

        try expectEqual(store.getState().sessions.first?.status, .working)

        // Subagent never sends subagent_stop -> watchdog expires it -> parent finishes to .done -> .idle
        Thread.sleep(forTimeInterval: 0.42)
        let final = try require(store.getState().sessions.first)
        try expectEqual(final.status, .idle)
        try expectEqual(final.subagents?.first?.status, .done)
    }

    static func nextTurnPrunesCompletedAndPreservesRunning() throws {
        let store = StateStore()
        let sid = "11111111-aaaa-bbbb-cccc-000000000004"
        let t0 = Date()
        func ts(_ offset: TimeInterval) -> String { ISO8601Date.string(from: t0.addingTimeInterval(offset)) }

        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, message: "Turn 1", timestamp: ts(0)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "done-sub", subagentName: "DoneOne", timestamp: ts(1)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStop, sessionId: sid, subagentId: "done-sub", timestamp: ts(2)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "live-sub", subagentName: "LiveOne", timestamp: ts(3)))

        var session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.count, 2)

        // New user_prompt prunes done-sub and keeps live-sub
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, message: "Turn 2", timestamp: ts(5)))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.map(\.id), ["live-sub"])

        // Add another finished subagent and verify clearEvents() clears finished but keeps live
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "done-2", timestamp: ts(6)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStop, sessionId: sid, subagentId: "done-2", timestamp: ts(7)))
        store.clearEvents()
        session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.map(\.id), ["live-sub"])

        // Interrupt terminates running subagents and transitions parent to .idle
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .interrupt, sessionId: sid, timestamp: ts(8)))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .idle)
        try expectEqual(session.activeSubagentCount, 0)
    }

    static func codexHierarchyAndLateBindingAdoption() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("light-codex-sub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let rootId = UUID().uuidString.lowercased()
        let childId = UUID().uuidString.lowercased()
        let grandId = UUID().uuidString.lowercased()
        let otherId = UUID().uuidString.lowercased()
        let attachedId = UUID().uuidString.lowercased()

        let dbPath = tmp.appendingPathComponent("state_5.sqlite").path
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let childSource = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(rootId)","depth":1,"agent_nickname":"Euler","agent_role":"explorer"}}}"#
        let grandSource = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(childId)","depth":2,"agent_role":"worker"}}}"#
        let otherSource = #"{"subagent":{"other":"memory_consolidation"}}"#
        let sql = """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            source TEXT NOT NULL,
            title TEXT NOT NULL,
            agent_nickname TEXT,
            agent_role TEXT,
            agent_path TEXT,
            attached_thread_parent_id TEXT
        );
        INSERT INTO threads VALUES ('\(rootId)', 'cli', 'Main Codex Task', NULL, NULL, NULL, NULL);
        INSERT INTO threads VALUES ('\(childId)', '\(childSource)', 'Explore files', 'Euler', 'explorer', '/root/euler', NULL);
        INSERT INTO threads VALUES ('\(grandId)', '\(grandSource)', 'Nested worker', NULL, 'worker', '/root/euler/worker', NULL);
        INSERT INTO threads VALUES ('\(otherId)', '\(otherSource)', 'Internal', NULL, NULL, NULL, NULL);
        INSERT INTO threads VALUES ('\(attachedId)', 'cli', 'Attached', NULL, NULL, '/root/reviewer', '\(rootId)');
        """
        try expectEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let rootInfo = CodexThreadInfo.read(threadId: rootId, codexHome: tmp.path)
        try expectEqual(rootInfo.kind, .root)
        try expect(rootInfo.relationshipKnown)
        try expectEqual(rootInfo.title, "Main Codex Task")

        let childInfo = CodexThreadInfo.read(threadId: childId, codexHome: tmp.path)
        try expectEqual(childInfo.kind, .subagent(rootParentId: rootId, name: "Euler"))

        let grandInfo = CodexThreadInfo.read(threadId: grandId, codexHome: tmp.path)
        try expectEqual(grandInfo.kind, .subagent(rootParentId: rootId, name: "worker"))

        let otherInfo = CodexThreadInfo.read(threadId: otherId, codexHome: tmp.path)
        try expectEqual(otherInfo.kind, .internalOther)

        let attachedInfo = CodexThreadInfo.read(threadId: attachedId, codexHome: tmp.path)
        try expectEqual(attachedInfo.kind, .subagent(rootParentId: rootId, name: "reviewer"))

        // Now verify StateStore late-binding adoption and subsequent direct routing
        let store = StateStore()
        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: rootId, message: "Main prompt"))
        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: childId, message: "Child prompt"))
        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: childId, tool: "exec_command", message: "exec_command: rg foo"))
        try expectEqual(store.getState().sessions.count, 2)

        store.adoptSessionAsSubagent(childKey: "codex::\(childId)", parentSessionId: rootId, name: "Euler")

        var sessions = store.getState().sessions
        try expectEqual(sessions.count, 1)
        try expectEqual(sessions[0].key, "codex::\(rootId)")
        try expectEqual(sessions[0].activeSubagentCount, 1)
        try expectEqual(sessions[0].subagents?.first?.name, "Euler")
        try expectEqual(sessions[0].subagents?.first?.currentAction, "搜索文件")

        // Subsequent events on childId route straight to rootId's subagent
        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: childId, tool: "apply_patch", message: "apply_patch"))
        sessions = store.getState().sessions
        try expectEqual(sessions.count, 1)
        try expectEqual(sessions[0].subagents?.first?.currentAction, "修改文件")

        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .stop, sessionId: rootId))
        try expectEqual(store.getState().sessions[0].status, .working)

        // Child denial via CodexReviewWatcher routes through childRoutes into root unreadApprovals
        store.recordCodexDenial(thread: childId, reason: "Command requires review")
        sessions = store.getState().sessions
        try expectEqual(sessions.count, 1)
        try expectEqual(sessions[0].status, .autoApprovalFailed)
        try expectEqual(sessions[0].unreadApprovals?.first?.message, "[Euler] Command requires review")

        // Ignoring an internalOther thread removes it and drops future events
        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: otherId, message: "Internal"))
        try expectEqual(store.getState().sessions.count, 2)
        store.ignoreSession(key: "codex::\(otherId)")
        try expectEqual(store.getState().sessions.count, 1)
        _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: otherId, tool: "bash"))
        try expectEqual(store.getState().sessions.count, 1)
    }

    static func orphanCreatesParentShell() throws {
        let store = StateStore()
        let parentId = UUID().uuidString.lowercased()
        let ts = ISO8601Date.nowString()

        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .subagentStart,
            sessionId: parentId,
            subagentId: "orphan-1",
            subagentName: "Explore",
            timestamp: ts
        ))
        var session = try require(store.getState().sessions.first)
        try expectEqual(session.key, "claude-code::\(parentId)")
        try expectEqual(session.status, .working)
        try expectEqual(session.activeSubagentCount, 1)

        _ = store.ingest(RawIncomingEvent(
            agent: .claudeCode,
            type: .subagentStop,
            sessionId: parentId,
            subagentId: "orphan-1",
            timestamp: ts
        ))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .done)
        try expectEqual(session.activeSubagentCount, 0)
    }

    static func firstChildSessionStartDoesNotDuplicateParent() throws {
        let store = StateStore()
        let rootId = UUID().uuidString.lowercased()
        let childId = UUID().uuidString.lowercased()
        let ts = ISO8601Date.nowString()

        // First event for an unseen parent is a child sessionStart -> must not leave a dangling key in sessionOrder.
        _ = store.ingest(RawIncomingEvent(
            agent: .codex,
            type: .sessionStart,
            sessionId: childId,
            parentSessionId: rootId,
            subagentName: "Explore",
            timestamp: ts
        ))
        try expectEqual(store.getState().sessions.count, 0)

        // Next event creates the parent shell exactly once.
        _ = store.ingest(RawIncomingEvent(
            agent: .codex,
            type: .toolUse,
            sessionId: childId,
            parentSessionId: rootId,
            subagentName: "Explore",
            tool: "exec_command",
            message: "exec_command: rg test",
            timestamp: ts
        ))
        let sessions = store.getState().sessions
        try expectEqual(sessions.count, 1)
        try expectEqual(Set(sessions.map(\.key)).count, 1)
        try expectEqual(sessions[0].key, "codex::\(rootId)")
        try expectEqual(sessions[0].activeSubagentCount, 1)

        // SessionGroup.make uses Dictionary(uniqueKeysWithValues:) and must not crash.
        let groups = SessionGroup.make(from: sessions, parentKeys: [:])
        try expectEqual(groups.count, 1)
    }

    static func multiHopExplicitParentFlattensToRoot() throws {
        // Case 1: Normal order (root -> child -> grandchild)
        do {
            let store = StateStore()
            let rootId = UUID().uuidString.lowercased()
            let childId = UUID().uuidString.lowercased()
            let grandId = UUID().uuidString.lowercased()
            let ts = ISO8601Date.nowString()

            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: rootId, message: "Root task", timestamp: ts))
            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: childId, parentSessionId: rootId, subagentName: "Child", tool: "Read", timestamp: ts))
            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: grandId, parentSessionId: childId, subagentName: "Grand", tool: "Bash", timestamp: ts))

            var sessions = store.getState().sessions
            try expectEqual(sessions.count, 1)
            try expectEqual(sessions[0].key, "codex::\(rootId)")
            try expectEqual(sessions[0].activeSubagentCount, 2)
            let subIds = Set(sessions[0].subagents?.map(\.id) ?? [])
            try expectEqual(subIds, Set([childId, grandId]))

            // Root & child stop while grandchild still runs -> root stays .working
            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .stop, sessionId: rootId, timestamp: ts))
            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .stop, sessionId: childId, timestamp: ts))
            sessions = store.getState().sessions
            try expectEqual(sessions.count, 1)
            try expectEqual(sessions[0].status, .working)
            try expectEqual(sessions[0].activeSubagentCount, 1)

            // Grandchild stops -> root converges to .done
            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .stop, sessionId: grandId, timestamp: ts))
            sessions = store.getState().sessions
            try expectEqual(sessions.count, 1)
            try expectEqual(sessions[0].status, .done)
            try expectEqual(sessions[0].activeSubagentCount, 0)
        }

        // Case 2: Out-of-order (grandchild declares child before child declares root)
        do {
            let store = StateStore()
            let rootId = UUID().uuidString.lowercased()
            let childId = UUID().uuidString.lowercased()
            let grandId = UUID().uuidString.lowercased()
            let ts = ISO8601Date.nowString()

            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: grandId, parentSessionId: childId, subagentName: "Grand", tool: "Bash", timestamp: ts))
            _ = store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: childId, parentSessionId: rootId, subagentName: "Child", tool: "Read", timestamp: ts))

            let sessions = store.getState().sessions
            try expectEqual(sessions.count, 1)
            try expectEqual(sessions[0].key, "codex::\(rootId)")
            try expectEqual(sessions[0].activeSubagentCount, 2)
            let subIds = Set(sessions[0].subagents?.map(\.id) ?? [])
            try expectEqual(subIds, Set([childId, grandId]))
        }
    }

    static func codexHookIgnoresToolPayloadAgentIds() throws {
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let hookBin = execDir.appendingPathComponent("light-hook").path
        try expect(FileManager.default.isExecutableFile(atPath: hookBin), "Missing light-hook at \(hookBin)")

        let store = StateStore()
        let ready = DispatchSemaphore(value: 0)
        final class PortBox: @unchecked Sendable { var value: UInt16 = 0 }
        let portBox = PortBox()

        let server = LocalHTTPServer(store: store, port: 0, onState: { state in
            if case .listening(let p) = state {
                portBox.value = p
                ready.signal()
            }
        })
        server.start()
        defer { server.stop() }
        try expectEqual(ready.wait(timeout: .now() + 5), .success)

        var env = ProcessInfo.processInfo.environment
        env["LIGHT_PORT"] = String(portBox.value)
        let rootId = "88888888-2222-3333-4444-555555555555"
        let childId = "88888888-2222-3333-4444-666666666666"

        func sendCodex(_ event: String, _ payload: [String: Any]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: hookBin)
            process.arguments = ["codex", event]
            process.environment = env
            let input = Pipe()
            process.standardInput = input
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            try expectEqual(process.terminationStatus, 0)
        }

        // Main session tool payload contains agent_id & parent_thread_id inside tool_input/tool_response -> must NOT misroute.
        try sendCodex("PreToolUse", [
            "session_id": rootId,
            "cwd": "/tmp",
            "tool_name": "mcp_query",
            "tool_input": [
                "agent_id": "not-a-subagent",
                "parent_thread_id": "not-a-parent",
                "agent_type": "Explore"
            ],
            "tool_response": [
                "subagent_id": "nested-resp-id"
            ]
        ])

        var sessions = store.getState().sessions
        try expectEqual(sessions.count, 1)
        try expectEqual(sessions[0].key, "codex::\(rootId)")
        try expectEqual(sessions[0].subagents, nil)
        try expectEqual(sessions[0].currentTool, "mcp_query")

        // Real Codex subagent metadata under source.subagent.thread_spawn IS recognized.
        try sendCodex("PreToolUse", [
            "session_id": childId,
            "cwd": "/tmp",
            "tool_name": "exec_command",
            "tool_input": ["command": "rg foo"],
            "source": [
                "subagent": [
                    "thread_spawn": [
                        "parent_thread_id": rootId,
                        "agent_nickname": "Euler"
                    ]
                ]
            ]
        ])

        sessions = store.getState().sessions
        try expectEqual(sessions.count, 1)
        try expectEqual(sessions[0].key, "codex::\(rootId)")
        try expectEqual(sessions[0].activeSubagentCount, 1)
        try expectEqual(sessions[0].subagents?.first?.name, "Euler")
    }

    static func internalHandbackPreservesPromptAndCompletedSubagents() throws {
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let hookBin = execDir.appendingPathComponent("light-hook").path
        try expect(FileManager.default.isExecutableFile(atPath: hookBin), "Missing light-hook at \(hookBin)")

        let store = StateStore()
        let ready = DispatchSemaphore(value: 0)
        final class PortBox: @unchecked Sendable { var value: UInt16 = 0 }
        let portBox = PortBox()

        let server = LocalHTTPServer(store: store, port: 0, onState: { state in
            if case .listening(let p) = state {
                portBox.value = p
                ready.signal()
            }
        })
        server.start()
        defer { server.stop() }
        try expectEqual(ready.wait(timeout: .now() + 5), .success)

        var env = ProcessInfo.processInfo.environment
        env["LIGHT_PORT"] = String(portBox.value)
        let sid = "99999999-1111-2222-3333-444444444444"

        func sendClaude(_ event: String, _ payload: [String: Any]) throws {
            var body = payload
            body["session_id"] = sid
            body["cwd"] = "/tmp"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: hookBin)
            process.arguments = ["claude", event]
            process.environment = env
            let input = Pipe()
            process.standardInput = input
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: body))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            try expectEqual(process.terminationStatus, 0)
        }

        try sendClaude("user_prompt", ["prompt": "开几个子agent试一下"])
        let initialStartedAt = try require(store.getState().sessions.first?.startedAt)
        try sendClaude("SubagentStart", ["agent_id": "sub-1", "agent_type": "Explore"])
        try sendClaude("SubagentStart", ["agent_id": "sub-2", "agent_type": "Explore"])
        try sendClaude("SubagentStop", ["agent_id": "sub-1", "agent_type": "Explore"])
        try sendClaude("SubagentStop", ["agent_id": "sub-2", "agent_type": "Explore"])

        // System injects <agent-message> hand-back UserPromptSubmit so main Claude can summarize.
        try sendClaude("user_prompt", ["prompt": "<agent-message from=\"sub-2\">\n[Subagent hand-back] report"])

        let session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .working)
        try expectEqual(session.lastPrompt, "开几个子agent试一下")
        try expectEqual(session.startedAt, initialStartedAt)
        try expectEqual(session.subagents?.count, 2)
        try expectEqual(session.recent.filter { $0.type == .userPrompt }.count, 1)
    }

    static func lateResultAfterFailureAndPhantomNotification() throws {
        let store = StateStore()
        let sid = "99999999-1111-2222-3333-555555555555"
        let t0 = Date()
        func ts(_ offset: TimeInterval) -> String { ISO8601Date.string(from: t0.addingTimeInterval(offset)) }

        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, message: "Task", timestamp: ts(0)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "s1", subagentName: "Worker", timestamp: ts(1)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .error, sessionId: sid, subagentId: "s1", message: "boom", timestamp: ts(2)))

        // Late tool_result within 2s after error must NOT revive s1 to .working
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .toolResult, sessionId: sid, subagentId: "s1", tool: "Bash", timestamp: ts(2.5)))
        var session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.first(where: { $0.id == "s1" })?.status, .error)

        // Notification for a non-existent subagent must NOT conjure a phantom .working subagent
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .stop, sessionId: sid, timestamp: ts(4)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .notification, sessionId: sid, subagentId: "ghost-sub", message: "ping", timestamp: ts(5)))
        session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.contains(where: { $0.id == "ghost-sub" }), false)
        try expectEqual(session.activeSubagentCount, 0)
    }

    static func mainWaitingTimeoutPreservesHealthySubagents() throws {
        let store = StateStore(timeouts: StateStore.Timeouts(
            doneLingerSeconds: 0.2,
            errorLingerSeconds: 0.2,
            staleWorkingSeconds: 2.0,
            staleWaitingSeconds: 0.12,
            subagentStaleWorkingSeconds: 2.0,
            idleGCSeconds: 10.0
        ))
        let sid = "99999999-1111-2222-3333-666666666666"
        let ts = ISO8601Date.nowString()

        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, timestamp: ts))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "healthy", subagentName: "Explore", timestamp: ts))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .approvalRequest, sessionId: sid, tool: "Bash", timestamp: ts))

        // Wait for main's staleWaitingSeconds (0.12s) to fire -> healthy subagent must stay .working
        Thread.sleep(forTimeInterval: 0.24)
        let session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .working)
        try expectEqual(session.activeSubagentCount, 1)
        try expectEqual(session.subagents?.first?.status, .working)
    }

    static func codexUnitVariantAndFallbackKeys() throws {
        // 1. Codex SQLite string variant {"subagent": "review"} -> .internalOther
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("light-codex-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let reviewId = UUID().uuidString.lowercased()
        let dbPath = tmp.appendingPathComponent("state_5.sqlite").path
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT NOT NULL, title TEXT NOT NULL);
        INSERT INTO threads VALUES ('\(reviewId)', '{"subagent":"review"}', 'Review');
        """
        try expectEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let reviewInfo = CodexThreadInfo.read(threadId: reviewId, codexHome: tmp.path)
        try expectEqual(reviewInfo.kind, .internalOther)

        // 2. Claude hook whitespace agent_id falls back to subagent_id; Codex payload session_id beats LIGHT_CODEX_SESSION_ID
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let hookBin = execDir.appendingPathComponent("light-hook").path
        let store = StateStore()
        let ready = DispatchSemaphore(value: 0)
        final class PortBox: @unchecked Sendable { var value: UInt16 = 0 }
        let portBox = PortBox()
        let server = LocalHTTPServer(store: store, port: 0, onState: { state in
            if case .listening(let p) = state {
                portBox.value = p
                ready.signal()
            }
        })
        server.start()
        defer { server.stop() }
        try expectEqual(ready.wait(timeout: .now() + 5), .success)

        var env = ProcessInfo.processInfo.environment
        env["LIGHT_PORT"] = String(portBox.value)
        env["LIGHT_CODEX_SESSION_ID"] = "aaaaaaaa-1111-2222-3333-444444444444"

        func runHook(_ args: [String], _ payload: [String: Any]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: hookBin)
            p.arguments = args
            p.environment = env
            let input = Pipe()
            p.standardInput = input
            try p.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
            try input.fileHandleForWriting.close()
            p.waitUntilExit()
            try expectEqual(p.terminationStatus, 0)
        }

        let claudeSid = "bbbbbbbb-1111-2222-3333-444444444444"
        try runHook(["claude", "SubagentStart"], [
            "session_id": claudeSid,
            "cwd": "/tmp",
            "agent_id": "   ",
            "subagent_id": "fallback-sub",
            "agent_type": "",
            "agent_name": "FallbackName"
        ])
        let claudeSession = try require(store.getState().sessions.first(where: { $0.agent == .claudeCode }))
        try expectEqual(claudeSession.subagents?.first?.id, "fallback-sub")
        try expectEqual(claudeSession.subagents?.first?.name, "FallbackName")

        let codexChild = "cccccccc-1111-2222-3333-444444444444"
        try runHook(["codex", "PreToolUse"], [
            "session_id": codexChild,
            "cwd": "/tmp",
            "tool_name": "exec_command",
            "source": #"{"subagent":{"thread_spawn":{"parent_thread_id":"aaaaaaaa-1111-2222-3333-444444444444","agent_nickname":"Gauss"}}}"#
        ])
        let codexSession = try require(store.getState().sessions.first(where: { $0.agent == .codex }))
        try expectEqual(codexSession.key, "codex::aaaaaaaa-1111-2222-3333-444444444444")
        try expectEqual(codexSession.subagents?.first?.id, codexChild)
        try expectEqual(codexSession.subagents?.first?.name, "Gauss")
    }

    static func capAndPinnedExclusion() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("light-sub-pin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let pinnedPath = tmp.appendingPathComponent("pinned-sessions.json").path

        let store = StateStore()
        store.configurePersistence(pinnedFilePath: pinnedPath, mode: .readWrite)
        let sid = "77777777-2222-3333-4444-555555555555"
        let t0 = Date()
        func ts(_ offset: TimeInterval) -> String { ISO8601Date.string(from: t0.addingTimeInterval(offset)) }

        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid, message: "Batch", timestamp: ts(0)))
        try expect(store.setPinned(key: "claude-code::\(sid)", pinned: true))

        // Start 55 completed subagents + 2 running subagents -> cap at 50, preserving running ones
        for i in 0..<55 {
            let id = String(format: "done-%02d", i)
            _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: id, subagentName: "Worker", timestamp: ts(Double(i) + 1)))
            _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStop, sessionId: sid, subagentId: id, timestamp: ts(Double(i) + 1.5)))
        }
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "live-1", subagentName: "Live", timestamp: ts(70)))
        _ = store.ingest(RawIncomingEvent(agent: .claudeCode, type: .subagentStart, sessionId: sid, subagentId: "live-2", subagentName: "Live", timestamp: ts(71)))

        let session = try require(store.getState().sessions.first)
        try expectEqual(session.subagents?.count, StateStore.subagentCap)
        try expectEqual(session.activeSubagentCount, 2)
        try expect(session.subagents?.contains(where: { $0.id == "live-1" }) == true)
        try expect(session.subagents?.contains(where: { $0.id == "done-00" }) == false)

        // Subagent duration formatting check
        let finished = try require(session.subagents?.first(where: { !$0.isRunning }))
        try expectEqual(TimeFormatting.subagentDuration(finished, now: t0.addingTimeInterval(200)), "0s")

        // Reloading pinned sessions in a new store must NOT restore subagents
        let reloaded = StateStore()
        reloaded.configurePersistence(pinnedFilePath: pinnedPath, mode: .readOnly)
        let restored = try require(reloaded.getState().sessions.first)
        try expectEqual(restored.key, "claude-code::\(sid)")
        try expectEqual(restored.subagents, nil)
    }

    static func claudeHookCliEndToEnd() throws {
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let hookBin = execDir.appendingPathComponent("light-hook").path
        try expect(FileManager.default.isExecutableFile(atPath: hookBin), "Missing light-hook at \(hookBin)")

        let store = StateStore()
        let ready = DispatchSemaphore(value: 0)
        final class PortBox: @unchecked Sendable { var value: UInt16 = 0 }
        let portBox = PortBox()

        let server = LocalHTTPServer(store: store, port: 0, onState: { state in
            if case .listening(let p) = state {
                portBox.value = p
                ready.signal()
            }
        })
        server.start()
        defer { server.stop() }
        try expectEqual(ready.wait(timeout: .now() + 5), .success)

        var env = ProcessInfo.processInfo.environment
        env["LIGHT_PORT"] = String(portBox.value)
        let sid = "66666666-2222-3333-4444-555555555555"

        func sendClaude(_ event: String, _ payload: [String: Any]) throws {
            var body = payload
            body["session_id"] = sid
            body["cwd"] = "/tmp"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: hookBin)
            process.arguments = ["claude", event]
            process.environment = env
            let input = Pipe()
            process.standardInput = input
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: body))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            try expectEqual(process.terminationStatus, 0)
        }

        try sendClaude("user_prompt", ["prompt": "Audit repo"])
        try sendClaude("SubagentStart", ["agent_id": "sub-abc", "agent_type": "Explore"])
        try sendClaude("tool_use", [
            "agent_id": "sub-abc",
            "agent_type": "Explore",
            "tool_name": "Read",
            "tool_input": ["file_path": "/tmp/Models.swift"]
        ])

        var session = try require(store.getState().sessions.first)
        try expectEqual(session.activeSubagentCount, 1)
        try expectEqual(session.subagents?.first?.name, "Explore")
        try expectEqual(session.subagents?.first?.currentAction, "读取文件 · Models.swift")
        try expectEqual(session.recent.map(\.type), [.userPrompt])

        try sendClaude("stop", [:])
        try expectEqual(store.getState().sessions.first?.status, .working)

        try sendClaude("SubagentStop", ["agent_id": "sub-abc", "agent_type": "Explore"])
        session = try require(store.getState().sessions.first)
        try expectEqual(session.status, .done)
        try expectEqual(session.activeSubagentCount, 0)
    }
}
