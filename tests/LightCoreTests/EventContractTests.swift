import Foundation
@testable import LightCore

enum EventContractTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Contract.roundTripsHookPayload", roundTripsHookPayload),
        ("Contract.preservesTerminalPresence", preservesTerminalPresence),
        ("Contract.rejectsInvalidFieldsWithoutChangingState", rejectsInvalidFieldsWithoutChangingState),
        ("Contract.ignoresStaleTurnsForReviewTracking", ignoresStaleTurnsForReviewTracking)
    ]

    private static func roundTripsHookPayload() throws {
        let value = RawIncomingEvent(
            agent: .codex, type: .toolResult, sessionId: "full-session", parentSessionId: "parent",
            subagentId: "worker", subagentName: "工人", turnId: "turn-1", cwd: "/tmp/a b",
            terminal: TerminalPayload(kind: "rex", id: "block:1", session: "session:1"), tool: "build",
            toolTarget: "Test.swift", toolCallId: "id-2", message: "编译完成", timestamp: "2026-03-01T06:26:23Z",
            autoApprovalFailed: true, isInternalPrompt: true
        )
        let data = try JSONEncoder().encode(value)
        let obj = try require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        try expectEqual(obj["agent"] as? String, "codex")
        try expectEqual(obj["type"] as? String, "tool_result")
        try expectEqual(obj["internalPrompt"] as? Bool, true)
        try expect(obj["terminalProvided"] == nil && obj["isInternalPrompt"] == nil)
        try expectEqual(try JSONDecoder().decode(RawIncomingEvent.self, from: data), value)
    }

    private static func preservesTerminalPresence() throws {
        func check(extra: String, present: Bool) throws {
            let data = Data(#"{"agent":"trae","type":"user_prompt","futureField":123\#(extra)}"#.utf8)
            let event = try JSONDecoder().decode(RawIncomingEvent.self, from: data)
            try expectEqual(event.terminalProvided, present)
            let encoded = try require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
            try expectEqual(encoded.keys.contains("terminal"), present)
            try expectEqual(encoded["terminal"] is NSNull, present)
        }
        try check(extra: "", present: false)
        try check(extra: #","terminal":null"#, present: true)
    }

    private static func request(_ json: String, host: String = "127.0.0.1:51789", mime: String = "application/json") -> LocalHTTPServer.ParsedRequest {
        .init(method: "POST", path: "/event", headers: ["host": host, "content-type": mime], body: Data(json.utf8))
    }

    private static func rejectsInvalidFieldsWithoutChangingState() throws {
        let store = StateStore()
        let api = LocalEventAPI(store: store, onCodexHook: nil, onReceived: nil)
        for (field, value) in [("turnId", "1"), ("cwd", "false"), ("message", "{}"), ("toolCallId", "[]"),
                               ("terminal", #"{"id":"missingKind"}"#), ("autoApprovalFailed", "1"), ("internalPrompt", #""true""#)] {
            let json = #"{"agent":"codex","type":"user_prompt","\#(field)":\#(value)}"#
            let response = api.response(to: request(json))
            try expectEqual(response.status, .badRequest)
            let result = try require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            try expectEqual(result["error"] as? String, "invalid " + field)
        }
        for bad in ["", "null", "[]", "{", #"{"agent":"codex","type":"broken"}"#] {
            try expectEqual(api.response(to: request(bad)).status, .badRequest)
        }
        let valid = #"{"agent":"codex","type":"user_prompt"}"#
        try expectEqual(api.response(to: request(valid, host: "localhost.somewhere")).status, .forbidden)
        try expectEqual(api.response(to: request(valid, mime: "text/plain")).status, .unsupportedMedia)
        try expect(store.getState().sessions.isEmpty)
    }

    private static func ignoresStaleTurnsForReviewTracking() throws {
        let store = StateStore()
        let callbacks = DispatchSemaphore(value: 0)
        let api = LocalEventAPI(store: store, onCodexHook: { _, _, _ in callbacks.signal() }, onReceived: nil)
        for (type, turn) in [("user_prompt", "first"), ("user_prompt", "second"), ("stop", "first"), ("user_prompt", "first")] {
            let body = #"{"agent":"codex","type":"\#(type)","sessionId":"one","turnId":"\#(turn)","message":"\#(turn)"}"#
            try expectEqual(api.response(to: request(body, mime: "application/json; charset=utf-8")).status, .ok)
        }
        try expectEqual(callbacks.wait(timeout: .now()), .success)
        try expectEqual(callbacks.wait(timeout: .now()), .success)
        try expectEqual(callbacks.wait(timeout: .now()), .timedOut)
        let row = try require(store.getState().sessions.first)
        try expectEqual(row.lastPrompt, "second")
        try expectEqual(row.status, .working)
    }
}
