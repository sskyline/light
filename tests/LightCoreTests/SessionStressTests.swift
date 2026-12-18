import Foundation
@testable import LightCore

/// Repeatable cross-session workloads. Use logical time for all state-machine assertions.
enum SessionStressTests {
    @MainActor static let allTests: [LightTest] = [
        ("Stress.boundsOrphanedThreadHints", boundsOrphanedThreadHints),
        ("Stress.parallelWorkspaces", parallelWorkspaces),
        ("Stress.replayMixedSessions", replayMixedSessions)
    ]

    private static func boundsOrphanedThreadHints() throws {
        var engine = SessionEngine()
        let now = SessionTime(wall: Date(timeIntervalSince1970: 0), uptime: 0)
        let active = RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "live", parentSessionId: "root")
        _ = engine.reduce(.hook(active), at: now)
        for i in 0..<(SessionEngine.hintWindow * 4) {
            _ = engine.reduce(.ignore("codex::internal\(i)"), at: now)
            _ = engine.reduce(.adopt(child: "codex::pending\(i)", parentID: "other", name: nil), at: now)
        }
        try expect(engine.ignored.count <= SessionEngine.hintWindow * 2)
        try expect(engine.routes.count <= SessionEngine.hintWindow * 2 + 1)
        try expect(engine.ignored.contains("codex::internal\(SessionEngine.hintWindow * 4 - 1)"))
        try expectEqual(engine.routes["codex::live"]?.parent.key, "codex::root")
        _ = engine.reduce(.hook(RawIncomingEvent(agent: .codex, type: .sessionEnd, sessionId: "live")), at: now)
        try expect(engine.routes["codex::live"] == nil)
        try expectEqual(engine.sessions["codex::root"]?.status, .done)
    }

    private static func parallelWorkspaces() throws {
        let store = StateStore()
        let ids = (0..<32).map { _ in UUID().uuidString.lowercased() }
        DispatchQueue.concurrentPerform(iterations: ids.count) { index in
            let id = ids[index]
            for turn in 0..<12 {
                let label = "\(index)-\(turn)"
                func send(_ type: EventType, turnID: String, child: String? = nil) {
                    store.ingest(RawIncomingEvent(agent: .codex, type: type, sessionId: id, subagentId: child,
                                                  turnId: turnID, cwd: "/tmp", message: label))
                }
                send(.userPrompt, turnID: label)
                send(.toolUse, turnID: label, child: "worker")
                send(.stop, turnID: "\(index)-\(turn - 1)")
                send(.toolResult, turnID: label)
                send(.stop, turnID: label)
                send(.subagentStop, turnID: label, child: "worker")
                if turn.isMultiple(of: 5) { _ = store.getState() }
            }
        }
        let rows = store.getState().sessions
        try expectEqual(Set(rows.map(\.key)), Set(ids.map { "codex::" + $0 }))
        for (index, id) in ids.enumerated() {
            let row = try require(rows.first { $0.key == "codex::" + id })
            try expectEqual(row.lastPrompt, "\(index)-11")
            try expectEqual(row.status, .done)
            try expectEqual(row.activeSubagentCount, 0)
            try expectEqual(store.getJumpTarget(key: row.key), .codex(id: id))
        }
    }

    private static func replayMixedSessions() throws {
        let events: [EventType] = [.userPrompt, .toolUse, .toolResult, .stop, .interrupt, .error, .notification,
                                    .approvalRequest, .autoApprovalFailed, .subagentStart, .subagentStop, .sessionEnd]
        var seed: UInt64 = 0xA13C_E409
        func pick(_ count: Int) -> Int {
            seed = 6364136223846793005 &* seed &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(count))
        }
        var engine = SessionEngine(timeouts: .init(doneLingerSeconds: 3, errorLingerSeconds: 1, staleWorkingSeconds: 12,
                                                  staleToolWorkingSeconds: 20, staleWaitingSeconds: 4,
                                                  subagentStaleWorkingSeconds: 7, idleGCSeconds: 24))
        var seen = Set<AgentStatus>()
        for step in 0..<3000 {
            let agent = AgentId.displayOrder[pick(4)]
            let id = String(pick(6))
            let key = agent.rawValue + "::" + id
            let time = Double(step) / 4
            let now = SessionTime(wall: Date(timeIntervalSince1970: time), uptime: time)
            for key in engine.order {
                if let due = engine.sessions[key]?.nextDeadline, due <= time {
                    _ = engine.reduce(.deadline(key), at: now)
                }
            }
            let action: SessionInput
            switch pick(24) {
            case 0: action = .edit(.remove(key))
            case 1: action = .edit(.clearEvents)
            case 2: action = .edit(.acknowledge(key: key, approvalIDs: nil))
            case 3: action = .edit(.pin(key: key, pinned: pick(2) == 0))
            default:
                let type = events[pick(events.count)]
                let worker = pick(3) == 0 ? "worker-\(pick(3))" : nil
                action = .hook(RawIncomingEvent(agent: agent, type: type, sessionId: id,
                                                 subagentId: worker, message: String(step)))
            }
            _ = engine.reduce(action, at: now)
            try expectEqual(engine.order.count, engine.sessions.count)
            try expectEqual(Set(engine.order), Set(engine.sessions.keys))
            for row in engine.sessions.values {
                seen.insert(row.status)
                try expect(row.recent.count <= SessionEngine.recentCap)
                try expectEqual(row.activityDeadline == nil, row.turn.activity == nil)
                if row.active { try expect(row.snapshot().turnEnd == nil) }
                if row.isPinned || !row.unread.isEmpty { try expect(row.gcDeadline == nil) }
                if row.status == .idle { try expect(row.turn.startedAt == nil, "Idle timer at step \(step)") }
                for task in row.children.values { try expectEqual(task.state.isRunning, task.deadline != nil) }
            }
        }
        try expectEqual(seen, [.idle, .working, .waiting, .done, .error, .autoApprovalFailed])
    }
}
