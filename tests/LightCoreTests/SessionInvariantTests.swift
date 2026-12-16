import Foundation
@testable import LightCore

/// Each sequence models events from independent producers (Hook, child threads, review polling).
enum SessionInvariantTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Session.lateTurnCannotEndOrChangeCurrentTurn", lateTurnCannotEndOrChangeCurrentTurn),
        ("Session.childWaitingSurvivesParentActivity", childWaitingSurvivesParentActivity),
        ("Session.childAlertSurvivesParentActivity", childAlertSurvivesParentActivity),
        ("Session.identifiedChildTurnsAreIndependent", identifiedChildTurnsAreIndependent),
        ("Session.untaggedHooksCanStillFinish", untaggedHooksCanStillFinish)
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
