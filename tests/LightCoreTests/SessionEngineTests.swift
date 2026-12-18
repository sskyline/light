import Foundation
@testable import LightCore

enum SessionEngineTests {
    @MainActor static let allTests: [LightTest] = [
        ("Engine.alertDeadlinesAreIndependentOfWork", alertDeadlinesAreIndependentOfWork),
        ("Engine.expiryUsesMonotonicTime", expiryUsesMonotonicTime),
        ("Engine.singleTimerReschedulesBursts", singleTimerReschedulesBursts),
        ("Engine.zeroIdleIntervalDoesNotSpin", zeroIdleIntervalDoesNotSpin),
        ("Engine.waitingParentAndChildHaveIndependentDeadlines", waitingParentAndChildHaveIndependentDeadlines),
        ("Engine.replayAndTurnBoundaries", replayAndTurnBoundaries),
        ("Engine.currentToolSurvivesLateAdoption", currentToolSurvivesLateAdoption),
        ("Engine.cyclicRelationshipsCannotDeleteRoot", cyclicRelationshipsCannotDeleteRoot),
        ("Engine.toolAndNonToolWorkingDeadlines", toolAndNonToolWorkingDeadlines),
        ("Engine.midTurnPromptPreservesTurnStart", midTurnPromptPreservesTurnStart)
    ]

    private static let key = "codex::root"
    private static func time(_ t: TimeInterval, wall: Double? = nil) -> SessionTime {
        SessionTime(wall: Date(timeIntervalSince1970: wall ?? (100 + t)), uptime: t)
    }

    private static func event(_ type: EventType, child: String? = nil, turn: String? = nil) -> SessionInput {
        .hook(RawIncomingEvent(agent: .codex, type: type, sessionId: "root", subagentId: child, turnId: turn))
    }

    private static func currentToolSurvivesLateAdoption() throws {
        var engine = SessionEngine()
        let request = RawIncomingEvent(agent: .codex, type: .approvalRequest, sessionId: "child",
                                       tool: "Read", toolTarget: "AppRuntime.swift")
        _ = engine.reduce(.hook(request), at: time(0))
        _ = engine.reduce(.adopt(child: "codex::child", parentID: "root", name: nil), at: time(1))
        let row = try require(engine.sessions[key]?.snapshot())
        try expectEqual(row.subagents?.first?.currentAction, "读取文件 · AppRuntime.swift")
        try expectEqual(row.subagents?.first?.currentTool, "Read")
        try expect(row.recent.isEmpty && row.currentTool == nil)
        _ = engine.reduce(.deadline(key), at: time(60))
        let finished = try require(engine.sessions[key]?.snapshot().subagents?.first)
        try expect(finished.currentAction == nil && finished.currentTool == nil && !finished.isRunning)
    }

    private static func alertDeadlinesAreIndependentOfWork() throws {
        var engine = SessionEngine()
        _ = engine.reduce(event(.userPrompt), at: time(0))
        _ = engine.reduce(event(.error, child: "a"), at: time(1))
        _ = engine.reduce(event(.autoApprovalFailed, child: "b"), at: time(2))
        _ = engine.reduce(event(.toolUse), at: time(4))
        try expectEqual(engine.sessions[key]?.status, .error)
        try expectEqual(engine.sessions[key]?.nextDeadline, 6)
        _ = engine.reduce(.deadline(key), at: time(6))
        try expectEqual(engine.sessions[key]?.status, .autoApprovalFailed)
        _ = engine.reduce(.deadline(key), at: time(62))
        try expectEqual(engine.sessions[key]?.status, .working)
        try expectEqual(engine.sessions[key]?.unread.count, 1)
        _ = engine.reduce(.deadline(key), at: time(724))
        try expectEqual(engine.sessions[key]?.status, .idle)
        try expect(engine.sessions[key]?.nextDeadline == nil)
        _ = engine.reduce(.edit(.acknowledge(key: key, approvalIDs: nil)), at: time(780))
        _ = engine.reduce(.deadline(key), at: time(4380))
        try expect(engine.sessions.isEmpty)
    }

    private static func singleTimerReschedulesBursts() throws {
        let queue = DispatchQueue(label: "com.light.test-deadlines")
        try queue.sync {
            let driver = DeadlineScheduler<String>(queue: queue, onWake: {})
            let future = ProcessInfo.processInfo.systemUptime + 1000
            for i in 0..<10_000 { driver.set(future + Double(i), for: "one") }
            try expectEqual(driver.count, 1)
            try expectEqual(driver.wakeTime, future)
            driver.set(future - 10, for: "two")
            driver.set(future - 10, for: "three")
            try expectEqual(driver.wakeTime, future - 10)
            try expectEqual(Set(driver.due(at: future - 10)), ["two", "three"])
            try expectEqual(driver.wakeTime, future + 9999)
            try expect(driver.due(at: future).isEmpty)
            driver.set(nil, for: "one")
            try expectEqual(driver.count, 0)
            try expect(driver.wakeTime == nil)
        }
    }

    private static func zeroIdleIntervalDoesNotSpin() throws {
        var engine = SessionEngine(timeouts: SessionTimeouts(idleGCSeconds: 0))
        _ = engine.reduce(event(.userPrompt), at: time(1))
        try expectEqual(engine.sessions[key]?.nextDeadline, 301)
        _ = engine.reduce(.deadline(key), at: time(301))
        try expect(engine.sessions.isEmpty)
    }

    private static func expiryUsesMonotonicTime() throws {
        var engine = SessionEngine()
        _ = engine.reduce(event(.userPrompt), at: time(0))
        _ = engine.reduce(event(.subagentStart, child: "worker"), at: time(5))
        _ = engine.reduce(event(.stop), at: time(10))
        _ = engine.reduce(.deadline(key), at: time(11, wall: 90_000))
        try expectEqual(engine.sessions[key]?.status, .working)
        _ = engine.reduce(.deadline(key), at: time(245, wall: 20))
        try expectEqual(engine.sessions[key]?.status, .done)
        try expectEqual(engine.sessions[key]?.nextDeadline, 253)
        _ = engine.reduce(.deadline(key), at: time(253))
        try expectEqual(engine.sessions[key]?.status, .idle)
        try expect(engine.sessions[key]?.turn.startedAt == nil)
    }

    private static func waitingParentAndChildHaveIndependentDeadlines() throws {
        var engine = SessionEngine()
        _ = engine.reduce(event(.approvalRequest), at: time(0))
        _ = engine.reduce(event(.toolUse, child: "worker"), at: time(59))
        _ = engine.reduce(.deadline(key), at: time(60))
        try expectEqual(engine.sessions[key]?.status, .working)
        _ = engine.reduce(event(.approvalRequest, child: "worker"), at: time(61))
        _ = engine.reduce(event(.toolUse), at: time(120))
        try expectEqual(engine.sessions[key]?.status, .waiting)
        _ = engine.reduce(.deadline(key), at: time(121))
        try expectEqual(engine.sessions[key]?.status, .working)
        try expectEqual(engine.sessions[key]?.children["worker"]?.state.status, .done)
    }

    private static func replayAndTurnBoundaries() throws {
        var engine = SessionEngine()
        _ = engine.reduce(event(.userPrompt, turn: "A"), at: time(0))
        _ = engine.reduce(event(.userPrompt, turn: "B"), at: time(1))
        let expected = engine.sessions[key]?.snapshot()
        for input in [event(.userPrompt, turn: "A"), event(.interrupt, turn: "A"),
                      .denial(thread: "root", turn: "A", reason: "Old alert")] {
            try expect(!engine.reduce(input, at: time(2)).changed)
            try expectEqual(engine.sessions[key]?.snapshot(), expected)
        }
        _ = engine.reduce(event(.stop, turn: "B"), at: time(3))
        _ = engine.reduce(.denial(thread: "root", turn: "B", reason: "Late review"), at: time(4))
        try expectEqual(engine.sessions[key]?.status, .done)
        try expectEqual(engine.sessions[key]?.unread.count, 1)
    }

    private static func cyclicRelationshipsCannotDeleteRoot() throws {
        var engine = SessionEngine()
        _ = engine.reduce(event(.userPrompt), at: time(0))
        _ = engine.reduce(.hook(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "child")), at: time(1))
        _ = engine.reduce(.adopt(child: "codex::child", parentID: "root", name: nil), at: time(2))
        _ = engine.reduce(.adopt(child: key, parentID: "child", name: nil), at: time(3))
        try expectEqual(engine.order, [key])
        try expectEqual(engine.sessions[key]?.children.count, 1)
    }

    private static func toolAndNonToolWorkingDeadlines() throws {
        var engine = SessionEngine()
        let start = time(0)
        _ = engine.reduce(event(.userPrompt, turn: "A"), at: start)
        try expectEqual(engine.sessions[key]?.nextDeadline, 300)
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)

        // Tool in flight extends the working timeout to 12 minutes.
        _ = engine.reduce(event(.toolUse, turn: "A"), at: time(10))
        try expectEqual(engine.sessions[key]?.nextDeadline, 730)
        _ = engine.reduce(.deadline(key), at: time(310))
        try expectEqual(engine.sessions[key]?.status, .working)

        // Tool completion switches back to the 5-minute non-tool timeout.
        _ = engine.reduce(event(.toolResult, turn: "A"), at: time(400))
        try expectEqual(engine.sessions[key]?.nextDeadline, 700)
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)

        // Exceeding the 12-minute tool timeout drops to idle without losing the turn's origin start time.
        _ = engine.reduce(event(.toolUse, turn: "A"), at: time(500))
        _ = engine.reduce(.deadline(key), at: time(1220))
        try expectEqual(engine.sessions[key]?.status, .idle)
        try expect(engine.sessions[key]?.turn.startedAt == nil)

        // When the long tool eventually returns, the original turn start time is restored.
        _ = engine.reduce(event(.toolResult, turn: "A"), at: time(1300))
        try expectEqual(engine.sessions[key]?.status, .working)
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)

        // An explicit Stop clears the preserved start time once the turn finishes.
        _ = engine.reduce(event(.stop, turn: "A"), at: time(1400))
        _ = engine.reduce(.deadline(key), at: time(1408))
        try expectEqual(engine.sessions[key]?.status, .idle)
        try expect(engine.sessions[key]?.turn.startedAt == nil)
        try expect(engine.sessions[key]?.turn.suspendedStartedAt == nil)
    }

    private static func midTurnPromptPreservesTurnStart() throws {
        var engine = SessionEngine()
        func prompt(_ agent: AgentId, _ session: String, _ text: String, turn: String? = nil) -> SessionInput {
            .hook(RawIncomingEvent(agent: agent, type: .userPrompt, sessionId: session, turnId: turn, message: text))
        }

        let start = time(0)
        _ = engine.reduce(prompt(.codex, "root", "initial", turn: "A"), at: start)
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)

        // Same-turn steer with matching turnId keeps startedAt and updates lastPrompt.
        _ = engine.reduce(prompt(.codex, "root", "follow-up", turn: "A"), at: time(60))
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)
        try expectEqual(engine.sessions[key]?.lastPrompt, "follow-up")

        // Untagged steer while active keeps startedAt and must not retire turn A.
        _ = engine.reduce(prompt(.codex, "root", "async answer", turn: nil), at: time(90))
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)
        try expectEqual(engine.sessions[key]?.lastPrompt, "async answer")
        _ = engine.reduce(event(.toolUse, turn: "A"), at: time(100))
        try expectEqual(engine.sessions[key]?.nextDeadline, 820)

        // Same-turn steer arriving after a stale timeout restores the original turn start time.
        _ = engine.reduce(.deadline(key), at: time(820))
        try expectEqual(engine.sessions[key]?.status, .idle)
        _ = engine.reduce(prompt(.codex, "root", "steer after timeout", turn: "A"), at: time(850))
        try expectEqual(engine.sessions[key]?.status, .working)
        try expectEqual(engine.sessions[key]?.turn.startedAt, start.timestamp)

        // A genuinely new turnId resets startedAt.
        let nextTurn = time(900)
        _ = engine.reduce(prompt(.codex, "root", "new task", turn: "B"), at: nextTurn)
        try expectEqual(engine.sessions[key]?.turn.startedAt, nextTurn.timestamp)

        // Claude Code has no Interrupt hook or turnId, so a new prompt while active still starts fresh.
        let claudeKey = "claude-code::c1"
        _ = engine.reduce(prompt(.claudeCode, "c1", "first"), at: time(0))
        let second = time(50)
        _ = engine.reduce(prompt(.claudeCode, "c1", "second"), at: second)
        try expectEqual(engine.sessions[claudeKey]?.turn.startedAt, second.timestamp)
    }
}
