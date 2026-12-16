import Foundation
import Network
@testable import LightCore

enum LightHookCLITests {
    static let allTests: [(String, () throws -> Void)] = [
        ("LightHook.claudeAndAntigravityEndToEnd", claudeAndAntigravityEndToEnd),
        ("LightHook.antigravityRepliesWhenPeerDisconnects", antigravityRepliesWhenPeerDisconnects),
        ("LightHook.ignoresCodexBackgroundTurns", ignoresCodexBackgroundTurns),
        ("LightHook.codexTurnIdentityAndLogPrivacy", codexTurnIdentityAndLogPrivacy),
    ]

    static func ignoresCodexBackgroundTurns() throws {
        try withCodex { store, _, send in
            try testBackgroundFilter(store: store, send: send)
        }
    }

    private typealias Sender = (String, String, [String: Any]) throws -> Void

    private static func withCodex(_ run: (StateStore, URL, Sender) throws -> Void) throws {
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let executable = execDir.appendingPathComponent("light-hook")
        try expect(FileManager.default.isExecutableFile(atPath: executable.path))

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("light-codex-hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let store = StateStore()
        let ready = DispatchSemaphore(value: 0)
        let server = LocalHTTPServer(store: store, port: 0, onState: { state in
            if case .listening = state { ready.signal() }
        })
        server.start()
        defer { server.stop() }
        try expectEqual(ready.wait(timeout: .now() + 5), .success)

        var env = ProcessInfo.processInfo.environment
        env["LIGHT_PORT"] = String(server.boundPort)
        env["TMPDIR"] = temp.path

        func send(_ event: String, sessionId: String, fields: [String: Any] = [:]) throws {
            var payload = fields
            payload["session_id"] = sessionId
            let process = Process()
            process.executableURL = executable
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

        try run(store, temp, send)
    }

    static func codexTurnIdentityAndLogPrivacy() throws {
        try withCodex { store, temp, send in
            let id = UUID().uuidString.lowercased()
            let first = UUID().uuidString.lowercased()
            let second = UUID().uuidString.lowercased()
            try send("UserPromptSubmit", id, ["prompt": "sensitive-prompt", "turn_id": first])
            let huge = "OK " + "a" + String(repeating: "\u{0301}", count: 20000)
            try send("UserPromptSubmit", id, ["turnId": second, "prompt": huge])
            try send("Stop", id, ["turn_id": first])
            let active = try require(store.getState().sessions.first)
            try expectEqual(active.status, .working)
            try expectEqual(active.lastPrompt, "OK ...")
            try send("PreToolUse", id, ["turnId": second, "tool_name": "private-tool-name", "call_id": "call"])
            try expectEqual(store.getState().sessions.first?.recent.first?.toolCallId, "call")
            try send("Stop", id, ["turn_id": second])
            try expectEqual(store.getState().sessions.first?.status, .done)
            let logURL = temp.appendingPathComponent("light-codex-hook.log")
            let log = try String(contentsOf: logURL, encoding: .utf8)
            try expect(log.contains("http_200"))
            for value in [id, "sensitive-prompt", "private-tool-name", FileManager.default.currentDirectoryPath] {
                try expect(!log.contains(value), "Unexpected user data in the Hook log")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
            try expectEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
    }

    private static func testBackgroundFilter(store: StateStore, send: Sender) throws {
        let prediction = """
        Do not call any tools and do not continue the task. Write the message the user is most likely to send you next, worded the way they write to you: a short, direct request of at most 20 words.
        """
        let branchName = """
        Generate a short git branch name that summarizes the coding task described below.
        Output ONLY the branch name on a single line, nothing else.

        User request:
        Add keyboard navigation.
        """
        let builtInSuggestion = "This is an app-generated request for a suggested next user message. The user did not write this message."
        for (prompt, endEvent) in [(prediction, "Interrupt"), (branchName, "Stop"), (builtInSuggestion, "Stop")] {
            let id = UUID().uuidString.lowercased()
            try send("UserPromptSubmit", id, ["prompt": prompt, "transcript_path": NSNull()])
            try expect(store.getState().sessions.isEmpty, "Background prompt appeared in the session list")
            try send("PreToolUse", id, ["tool_name": "Bash"])
            try send(endEvent, id, [:])
            try expect(store.getState().sessions.isEmpty, "A follow-up event created an orphan session")
        }

        let persisted = UUID().uuidString.lowercased()
        try send("UserPromptSubmit", persisted, ["prompt": branchName, "transcript_path": "/tmp/rollout.jsonl"])
        let normal = UUID().uuidString.lowercased()
        try send("UserPromptSubmit", normal, ["prompt": "Generate a short git branch name for this change."])
        try expectEqual(Set(store.getState().sessions.map(\.key)), ["codex::\(persisted)", "codex::\(normal)"])
    }

    static func claudeAndAntigravityEndToEnd() throws {
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let hookBin = execDir.appendingPathComponent("light-hook").path
        try expect(FileManager.default.isExecutableFile(atPath: hookBin), "Missing light-hook executable at \(hookBin)")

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
        env.removeValue(forKey: "REX_SESSION")
        env["REX_BLOCK"] = "block:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let id = "55555555-2222-3333-4444-555555555555"
        func postClaude(_ event: String, _ fields: [String: Any]) throws {
            var payload = fields
            payload["session_id"] = id
            payload["cwd"] = "/tmp"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: hookBin)
            process.arguments = ["claude", event]
            process.environment = env
            let input = Pipe()
            process.standardInput = input
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            try expectEqual(process.terminationStatus, 0)
        }

        let longPrompt = String(repeating: "a", count: 40 * 1024)
        let longCommand = String(repeating: "日志", count: 8000)
        let combining = "OK " + "a" + String(repeating: "\u{0301}", count: 20000)
        for (prompt, summary) in [
            ("ship swift", "ship swift"),
            (longPrompt, String(longPrompt.prefix(400)) + "…"),
            (combining, "OK …")
        ] {
            try postClaude("user_prompt", ["prompt": prompt])
            let session = try require(store.getState().sessions.first)
            try expectEqual(session.key, "claude-code::" + id)
            try expectEqual(session.recent.first?.type, .userPrompt)
            try expectEqual(session.lastPrompt, summary)
        }
        try postClaude("tool_use", ["tool_name": "Bash", "tool_use_id": "test-call", "tool_input": ["command": longCommand]])
        let tool = try require(store.getState().sessions.first?.recent.first)
        try expectEqual(tool.type, .toolUse)
        try expectEqual(tool.toolCallId, "test-call")
        try expectEqual(tool.message, String(("Bash: " + longCommand).prefix(400)) + "…")

        // Verify Antigravity still returns a passive {} response.
        try checkAntigravityReply(hookBin: hookBin, environment: env)

        // Verify both events landed in StateStore
        let sessions = store.getState().sessions
        try expectEqual(sessions.count, 2)
        let claude = try require(sessions.first(where: { $0.agent == .claudeCode }))
        try expectEqual(claude.jumpTarget, .rex)
        let block = try require(env["REX_BLOCK"])
        try expectEqual(store.getJumpTarget(key: claude.key), .rex(session: nil, id: block))
        let owner = "session:11111111-2222-3333-4444-555555555555"
        store.updateJumpTarget(key: claude.key, jump: .rex(session: owner, id: block))
        try postClaude("tool_use", ["tool_name": "Read"])
        try expectEqual(store.getJumpTarget(key: claude.key), .rex(session: owner, id: block))

        let ag = try require(sessions.first(where: { $0.agent == .antigravity }))
        try expectEqual(ag.status, .working)

        let cases: [(String, [String: Any], EventType, String?)] = [
            ("Stop", ["terminationReason": "DONE", "error": ""], .stop, "DONE"),
            ("Stop", ["fullyIdle": false, "error": "  \n"], .toolResult, "后台任务仍在运行"),
            ("Stop", ["terminationReason": "ERROR", "error": ""], .error, "ERROR"),
            ("Stop", ["error": "request failed"], .error, "request failed"),
            ("PostToolUse", ["toolCall": ["name": "view_file"], "error": ""], .toolResult, "view_file completed"),
            ("PostToolUse", ["error": "file missing"], .toolResult, "工具失败：file missing")
        ]
        for (hookEvent, fields, expectedType, expectedMessage) in cases {
            try checkAntigravityReply(hookBin: hookBin, environment: env, event: hookEvent, fields: fields)
            let latest = try require(store.getState().sessions.first { $0.key == ag.key }?.recent.first)
            try expectEqual(latest.type, expectedType)
            try expectEqual(latest.message, expectedMessage)
        }
    }

    static func antigravityRepliesWhenPeerDisconnects() throws {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("light-hook")
        try expect(FileManager.default.isExecutableFile(atPath: executable.path))
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { connection in
            connection.cancel()
            disconnected.signal()
        }
        listener.start(queue: DispatchQueue(label: "LightHookTests.disconnect"))
        defer { listener.cancel() }
        try expectEqual(ready.wait(timeout: .now() + 5), .success)
        var env = ProcessInfo.processInfo.environment
        env["LIGHT_PORT"] = String(try require(listener.port).rawValue)
        try checkAntigravityReply(hookBin: executable.path, environment: env)
        try expectEqual(disconnected.wait(timeout: .now() + 5), .success)
    }

    private static func checkAntigravityReply(hookBin: String, environment: [String: String],
                                              event: String = "PreInvocation", fields: [String: Any] = ["invocationNum": 0]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: hookBin)
        process.arguments = ["antigravity", event]
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        var payload = fields
        payload["conversationId"] = "66666666-2222-3333-4444-555555555555"
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try expectEqual(process.terminationStatus, 0)
        try expectEqual(response, Data("{}\n".utf8))
    }
}
