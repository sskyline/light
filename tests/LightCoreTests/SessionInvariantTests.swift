import Foundation
@testable import LightCore

/// Each sequence models events from independent producers (Hook, child threads, review polling).
enum SessionInvariantTests {
    @MainActor static let allTests: [LightTest] = [
        ("Session.lateTurnCannotEndOrChangeCurrentTurn", lateTurnCannotEndOrChangeCurrentTurn),
        ("Session.childWaitingSurvivesParentActivity", childWaitingSurvivesParentActivity),
        ("Session.childAlertSurvivesParentActivity", childAlertSurvivesParentActivity),
        ("Session.identifiedChildTurnsAreIndependent", identifiedChildTurnsAreIndependent),
        ("Session.untaggedHooksCanStillFinish", untaggedHooksCanStillFinish),
        ("Session.childCannotClaimParentTerminal", childCannotClaimParentTerminal),
        ("Session.delayedTerminalEventsCannotReviveEndedPin", delayedTerminalEventsCannotReviveEndedPin),
        ("Session.replayedPromptPreservesTurn", replayedPromptPreservesTurn)
    ]

    private static let id = "aaaa0000-aaaa-4000-8000-000000000001"

    private static func event(_ type: EventType, turn: String? = nil, child: String? = nil) -> RawIncomingEvent {
        RawIncomingEvent(agent: .codex, type: type, sessionId: id, subagentId: child,
                         turnId: turn, message: turn)
    }

    private static func lateTurnCannotEndOrChangeCurrentTurn() throws {
        let store = StateStore()
        store.ingest(event(.userPrompt, turn: "first"))
        store.ingest(event(.userPrompt, turn: "second"))
        let before = store.getState()
        for type in [EventType.stop, .interrupt, .error, .approvalRequest, .autoApprovalFailed, .toolUse, .toolResult] {
            store.ingest(event(type, turn: "first"))
            try expectEqual(store.getState(), before, "Late \(type) changed the next turn")
        }
        store.ingest(event(.approvalRequest, turn: "second"))
        try expectEqual(store.getState().sessions.first?.status, .waiting)
        store.ingest(event(.stop, turn: "second"))
        try expectEqual(store.getState().sessions.first?.status, .done)
    }

    private static func childWaitingSurvivesParentActivity() throws {
        for type in [EventType.toolUse, .toolResult, .stop] {
            for childFirst in [false, true] {
                let store = StateStore()
                store.ingest(event(.userPrompt))
                let parent = event(type)
                let child = event(.approvalRequest, child: "review")
                for item in childFirst ? [child, parent] : [parent, child] { store.ingest(item) }
                let session = try require(store.getState().sessions.first)
                try expectEqual(session.status, .waiting, "\(type) hid the waiting child")
                try expectEqual(session.subagents?.first?.status, .waiting)
                store.ingest(event(.toolResult, child: "review"))
                try expectEqual(store.getState().sessions.first?.status, .working)
            }
        }
    }

    private static func childAlertSurvivesParentActivity() throws {
        for (type, expected) in [(EventType.error, AgentStatus.error), (.autoApprovalFailed, .autoApprovalFailed)] {
            let store = StateStore()
            store.ingest(event(.userPrompt))
            store.ingest(event(type, child: "worker"))
            for activity in [EventType.toolUse, .toolResult, .stop] {
                store.ingest(event(activity))
                try expectEqual(store.getState().sessions.first?.status, expected)
            }
            store.ingest(event(.userPrompt))
            try expectEqual(store.getState().sessions.first?.status, .working)
        }
    }

    private static func identifiedChildTurnsAreIndependent() throws {
        let store = StateStore()
        store.ingest(event(.userPrompt, turn: "parent"))
        store.ingest(event(.userPrompt, turn: "a", child: "worker"))
        store.ingest(event(.userPrompt, turn: "b", child: "worker"))
        store.ingest(event(.stop, turn: "a", child: "worker"))
        store.ingest(event(.stop, turn: "parent"))
        try expectEqual(store.getState().sessions.first?.status, .working)
        store.ingest(event(.stop, turn: "b", child: "worker"))
        try expectEqual(store.getState().sessions.first?.status, .done)
    }

    private static func childCannotClaimParentTerminal() throws {
        let parent = "codex::" + id
        let worker = UUID().uuidString.lowercased()
        let workerPane = TerminalPayload(kind: "ghostty", id: UUID().uuidString)
        for explicit in [true, false] {
            let store = StateStore()
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: worker,
                                          parentSessionId: explicit ? id : nil, cwd: "/worker", terminal: workerPane))
            if !explicit { store.adoptSessionAsSubagent(childKey: "codex::" + worker, parentSessionId: id, name: nil) }
            try expectEqual(store.getJumpTarget(key: parent), .codex(id: id))
            try expect(store.getResumeContext(key: parent)?.cwd == nil)
            let actual = UUID().uuidString
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id, cwd: "/main",
                                          terminal: TerminalPayload(kind: "ghostty", id: actual)))
            try expectEqual(store.getJumpTarget(key: parent), .ghostty(id: actual))
            try expectEqual(store.getResumeContext(key: parent)?.cwd, "/main")
        }
    }

    private static func delayedTerminalEventsCannotReviveEndedPin() throws {
        let store = StateStore()
        store.ingest(event(.userPrompt, turn: "one"))
        try expect(store.setPinned(key: "codex::" + id, pinned: true))
        store.ingest(event(.sessionEnd, turn: "one"))
        let ended = store.getState()
        for type in [EventType.toolUse, .approvalRequest, .toolResult, .stop, .userPrompt] {
            store.ingest(event(type, turn: "one"))
            try expectEqual(store.getState(), ended, "Late \(type) revived ended session")
        }
        store.ingest(event(.userPrompt, turn: "two"))
        try expectEqual(store.getState().sessions.first?.status, .working)
    }

    private static func replayedPromptPreservesTurn() throws {
        let store = StateStore()
        store.ingest(event(.userPrompt, turn: "one"))
        store.ingest(event(.autoApprovalFailed, turn: "one"))
        let alert = store.getState()
        store.ingest(event(.userPrompt, turn: "one"))
        try expectEqual(store.getState(), alert)
        store.ingest(event(.userPrompt, turn: "two"))
        store.ingest(event(.stop, turn: "two"))
        let done = store.getState()
        store.ingest(event(.userPrompt, turn: "two"))
        try expectEqual(store.getState(), done)
    }

    private static func untaggedHooksCanStillFinish() throws {
        let store = StateStore()
        store.ingest(event(.userPrompt, turn: "first"))
        store.ingest(event(.stop))
        try expectEqual(store.getState().sessions.first?.status, .done)
        store.ingest(event(.userPrompt))
        store.ingest(event(.toolUse, turn: "next"))
        store.ingest(event(.stop, turn: "next"))
        try expectEqual(store.getState().sessions.first?.status, .done)
    }
}
