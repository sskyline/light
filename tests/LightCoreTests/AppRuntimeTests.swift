import Foundation
@testable import LightCore

enum AppRuntimeTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Runtime.profileIsolation", profileIsolation),
        ("Runtime.exclusiveWriterAndRestart", exclusiveWriterAndRestart),
        ("Runtime.discardsStoppedRunCallbacks", discardsStoppedRunCallbacks),
        ("Runtime.workspacesFollowEventTime", workspacesFollowEventTime)
    ]

    private static func withProfile(_ run: @MainActor (RuntimeConfiguration) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("light-runtime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let configuration = RuntimeConfiguration(environment: [
            "LIGHT_TEST_HOME": dir.path, "LIGHT_DATA_DIR": dir.appendingPathComponent("data").path,
            "LIGHT_PORT": "0", "CLAUDE_CONFIG_DIR": "/ignored/claude", "CODEX_HOME": "/ignored/codex"
        ], smokeTest: true)
        try MainActor.assumeIsolated { try run(configuration) }
    }

    @MainActor
    private static func waitForListener(_ runtime: AppRuntime) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while runtime.listeningPort == nil && !runtime.status.readOnly && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try expect(runtime.listeningPort != nil, runtime.status.status)
    }

    private static func profileIsolation() throws {
        try withProfile { config in
            try expectEqual(config.port, 0)
            try expect(config.paths.codexDir.hasSuffix("/.codex"))
            try expect(config.paths.claudeDir.hasSuffix("/.claude"))
            try expect(config.adapterEnvironment.isEmpty)
            let normal = RuntimeConfiguration(environment: config.environment)
            try expectEqual(normal.port, LocalHTTPServer.defaultPort)
            try expectEqual(normal.paths.codexDir, "/ignored/codex")
            try expectEqual(normal.paths.claudeDir, "/ignored/claude")
            try expectEqual(normal.homeOverride, nil)
        }
    }

    private static func exclusiveWriterAndRestart() throws {
        try withProfile { config in
            let first = AppRuntime(configuration: config, probe: { _ in false })
            let second = AppRuntime(configuration: config, probe: { _ in false })
            defer { first.stop(); second.stop() }
            let store = first.store
            first.start()
            first.start()
            try waitForListener(first)
            try expect(first.store === store)
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "pinned"))
            let key = "codex::pinned"
            try expect(store.setPinned(key: key, pinned: true))
            second.start()
            try expect(second.status.readOnly)
            try expect(second.listeningPort == nil)
            try expectEqual(second.store.getState().sessions.first?.key, key)
            try expect(!second.store.setPinned(key: key, pinned: false))
            first.stop()
            first.stop()
            try expect(!first.status.running)
            second.stop()
            second.start()
            try waitForListener(second)
            try expect(!second.status.readOnly)
            try expectEqual(second.store.getState().sessions.map(\.key), [key])
            try expect(second.store.setPinned(key: key, pinned: false))
        }
    }

    private static func discardsStoppedRunCallbacks() throws {
        try withProfile { config in
            let runtime = AppRuntime(configuration: config, probe: { _ in true })
            defer { runtime.stop() }
            var snapshots: [AppStateSnapshot] = []
            var states: [ServiceStatus] = []
            runtime.onSnapshot = { snapshots.append($0) }
            runtime.onStatus = { states.append($0) }
            runtime.start()
            runtime.store.ingest(RawIncomingEvent(agent: .trae, type: .userPrompt, sessionId: "stale"))
            runtime.stop()
            runtime.start()
            try waitForListener(runtime)
            try expectEqual(states.filter(\.running).count, 1)
            try expect(!snapshots.isEmpty && snapshots.allSatisfy { $0.sessions.isEmpty })
            try expect(runtime.store.getState().sessions.isEmpty)
        }
    }

    private static func workspacesFollowEventTime() throws {
        let store = StateStore()
        for (agent, path, t) in [(AgentId.codex, "/new", 3.0), (.claudeCode, "/other", 4.0),
                                 (.codex, "/old", 1.0), (.codex, "invalid", 5.0)] {
            store.ingest(RawIncomingEvent(agent: agent, type: .userPrompt, sessionId: UUID().uuidString, cwd: path,
                                          timestamp: ISO8601Date.string(from: Date(timeIntervalSince1970: t))))
        }
        try expectEqual(store.recentWorkspaces(), [.codex: "/new", .claudeCode: "/other"])
    }
}
