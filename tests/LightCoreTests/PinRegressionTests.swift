import Foundation
@testable import LightCore

enum PinRegressionTests {
    @MainActor static let allTests: [LightTest] = [
        ("Pins.firstNetworkEventKeepsRestoredPin", firstNetworkEventKeepsRestoredPin),
        ("Pins.startupAndTimestampRoundTrip", startupAndTimestampRoundTrip),
        ("Pins.shortKeysPreserveDistinctSessions", shortKeysPreserveDistinctSessions),
        ("Pins.failedWriteDoesNotPublishPin", failedWriteDoesNotPublishPin),
        ("Pins.optionalNavigationDoesNotInvalidatePin", optionalNavigationDoesNotInvalidatePin),
        ("Pins.lateAdoptionTransfersPinToRoot", lateAdoptionTransfersPinToRoot),
        ("Pins.unreadablePinFileIsNotOverwritten", unreadablePinFileIsNotOverwritten),
        ("Pins.pendingUIEditsDrainBeforeUnlock", pendingUIEditsDrainBeforeUnlock),
        ("Pins.drainBeforeUnlockKeepsLatestState", drainBeforeUnlockKeepsLatestState),
        ("Pins.readOnlyAndPartialFilesRejectMutations", readOnlyAndPartialFilesRejectMutations),
        ("Navigation.terminalWinsDuringDesktopLookup", terminalWinsDuringDesktopLookup),
    ]

    private static func withHome(_ body: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("light-pins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }

    private static func pendingUIEditsDrainBeforeUnlock() throws {
        try withHome { home in
            let path = home.appendingPathComponent("pins.json").path
            let writer = StateStore(pinnedFilePath: path)
            for id in ["a", "b"] {
                writer.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id, message: id))
                writer.submit(.pin(key: "codex::" + id, pinned: true))
            }
            writer.submit(.clearEvents)
            writer.submit(.remove("codex::a"))
            writer.suspendPersistence()
            let restored = StateStore(pinnedFilePath: path).getState().sessions
            try expectEqual(restored.map(\.key), ["codex::b"])
            try expect(restored[0].recent.isEmpty)
            try expectEqual(restored[0].lastPrompt, "b")
        }
    }

    private static func firstNetworkEventKeepsRestoredPin() throws {
        try withHome { home in
            let path = home.appendingPathComponent("pins.json").path
            let writer = StateStore(pinnedFilePath: path)
            writer.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "startup"))
            try expect(writer.setPinned(key: "codex::startup", pinned: true))
            let store = StateStore()
            let delivered = DispatchSemaphore(value: 0)
            let server = LocalHTTPServer(store: store, port: 0, prepareForRequests: {
                store.configurePersistence(pinnedFilePath: path, mode: .readWrite)
            }, onState: { state in
                guard case .listening(let port) = state, store.getState().sessions.first?.isPinned == true else { return }
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/event")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data(#"{"agent":"codex","sessionId":"startup","type":"user_prompt","message":"first"}"#.utf8)
                URLSession.shared.dataTask(with: request) { _, response, _ in
                    if (response as? HTTPURLResponse)?.statusCode == 200 { delivered.signal() }
                }.resume()
            })
            server.start()
            defer { server.stop() }
            try expectEqual(delivered.wait(timeout: .now() + 5), .success)
            let session = try require(StateStore(pinnedFilePath: path).getState().sessions.first)
            try expect(session.isPinned)
            try expectEqual(session.lastPrompt, "first")
        }
    }

    private static func startupAndTimestampRoundTrip() throws {
        try withHome { home in
            let file = home.appendingPathComponent("pins.json")
            let key = "claude-code::test"
            let writer = StateStore(pinnedFilePath: file.path)
            let event = writer.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: "test", timestamp: "bad-date"))
            try expect(ISO8601Date.parse(event.timestamp) != nil)
            try expect(writer.setPinned(key: key, pinned: true))
            let reader = StateStore()
            reader.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: "test", message: "first new event"))
            reader.configurePersistence(pinnedFilePath: file.path, mode: .readWrite)
            let live = try require(reader.getState().sessions.first)
            try expect(live.isPinned)
            try expectEqual(live.lastPrompt, "first new event")

            let original = try Data(contentsOf: file)
            reader.suspendPersistence()
            try expect(reader.setPinned(key: key, pinned: false))
            try expectEqual(try Data(contentsOf: file), original)
            let oldData = String(decoding: original, as: UTF8.self).replacingOccurrences(of: event.timestamp, with: "bad-old-date")
            try Data(oldData.utf8).write(to: file)
            let recovered = try require(StateStore(pinnedFilePath: file.path).getState().sessions.first)
            try expect(recovered.isPinned)
            try expect(ISO8601Date.parse(recovered.lastEventAt) != nil)
        }
    }

    private static func shortKeysPreserveDistinctSessions() throws {
        try withHome { home in
            let file = home.appendingPathComponent("pins.json")
            let first = "legacy-prefix-one", second = "legacy-prefix-two"
            let short = Validation.shortSessionId(first)
            try expectEqual(short, Validation.shortSessionId(second))
            let original = StateStore(pinnedFilePath: file.path)
            original.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: short))
            try expect(original.setPinned(key: "claude-code::\(short)", pinned: true))
            let restored = StateStore(pinnedFilePath: file.path)
            for id in [first, second] {
                restored.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: id))
            }
            try expectEqual(restored.getState().sessions.count, 3)
            try expectEqual(restored.getState().sessions.filter(\.isPinned).map(\.key), ["claude-code::\(short)"])
            try expect(restored.setPinned(key: "claude-code::\(first)", pinned: true))
            let afterRestart = StateStore(pinnedFilePath: file.path).getState().sessions
            try expectEqual(Set(afterRestart.map(\.key)), Set(["claude-code::\(short)", "claude-code::\(first)"]))
        }
    }

    private static func failedWriteDoesNotPublishPin() throws {
        try withHome { home in
            let parent = home.appendingPathComponent("not-a-directory")
            try Data().write(to: parent)
            let store = StateStore(pinnedFilePath: parent.appendingPathComponent("pins.json").path)
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "task"))
            try expect(!store.setPinned(key: "codex::task", pinned: true))
            try expectEqual(store.getState().sessions.first?.isPinned, false)
        }
    }

    private static func optionalNavigationDoesNotInvalidatePin() throws {
        try withHome { home in
            let url = home.appendingPathComponent("pins.json")
            let id = UUID().uuidString.lowercased()
            let store = StateStore(pinnedFilePath: url.path)
            store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: id, message: "Keep me"))
            try expect(store.setPinned(key: "claude-code::" + id, pinned: true))
            var file = try require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var sessions = try require(file["sessions"] as? [[String: Any]])
            for jump in [["kind": "retired-app", "id": id], ["kind": "rex", "id": "bad"]] {
                sessions[0]["jump"] = jump
                file["sessions"] = sessions
                try JSONSerialization.data(withJSONObject: file).write(to: url)
                let loaded = StateStore(pinnedFilePath: url.path)
                let session = try require(loaded.getState().sessions.first)
                try expect(session.isPinned)
                try expectEqual(session.lastPrompt, "Keep me")
                try expect(session.jumpTarget == nil)
                try expectEqual(loaded.getResumeContext(key: session.key)?.sessionId, id)
            }
        }
    }

    private static func lateAdoptionTransfersPinToRoot() throws {
        try withHome { home in
            let path = home.appendingPathComponent("pins.json").path
            let childId = UUID().uuidString.lowercased()
            let rootId = UUID().uuidString.lowercased()
            let store = StateStore(pinnedFilePath: path)
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: childId))
            try expect(store.setPinned(key: "codex::" + childId, pinned: true))
            store.adoptSessionAsSubagent(childKey: "codex::" + childId, parentSessionId: rootId, name: nil)
            for reader in [store, StateStore(pinnedFilePath: path)] {
                let pins = reader.getState().sessions.filter(\.isPinned)
                try expectEqual(pins.map(\.key), ["codex::" + rootId])
                try expectEqual(reader.getResumeContext(key: "codex::" + rootId)?.sessionId, rootId)
            }
        }
    }

    private static func unreadablePinFileIsNotOverwritten() throws {
        try withHome { home in
            let url = home.appendingPathComponent("pins.json")
            for raw in ["{partial", #"{"version":999,"sessions":[]}"#] {
                let data = Data(raw.utf8)
                try data.write(to: url)
                let store = StateStore(pinnedFilePath: url.path)
                store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "task"))
                try expect(!store.setPinned(key: "codex::task", pinned: true))
                try expectEqual(try Data(contentsOf: url), data)
            }
        }
    }

    private static func drainBeforeUnlockKeepsLatestState() throws {
        try withHome { home in
            let path = home.appendingPathComponent("pins.json").path
            let store = StateStore(pinnedFilePath: path)
            let id = UUID().uuidString.lowercased()
            let key = "claude-code::" + id
            store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: id))
            try expect(store.setPinned(key: key, pinned: true))
            for index in 1...50 {
                store.ingest(RawIncomingEvent(agent: .claudeCode, type: .toolUse, sessionId: id,
                                              cwd: "/tmp/dir\(index)", tool: "Read"))
            }
            store.suspendPersistence()
            let reader = StateStore(pinnedFilePath: path)
            try expectEqual(reader.getResumeContext(key: key)?.cwd, "/tmp/dir50")
            let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
            try expectEqual(mode?.intValue, 0o600)
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["pins.json"])
        }
    }

    private static func readOnlyAndPartialFilesRejectMutations() throws {
        try withHome { home in
            let url = home.appendingPathComponent("pins.json")
            let store = StateStore(pinnedFilePath: url.path)
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: "task"))
            try expect(store.setPinned(key: "codex::task", pinned: true))
            let reader = StateStore()
            reader.configurePersistence(pinnedFilePath: url.path, mode: .readOnly)
            try expect(!reader.setPinned(key: "codex::task", pinned: false))
            var file = try require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var rows = try require(file["sessions"] as? [[String: Any]])
            rows.append(["malformed": true])
            file["sessions"] = rows
            let partial = try JSONSerialization.data(withJSONObject: file)
            try partial.write(to: url)
            let recovered = StateStore(pinnedFilePath: url.path)
            try expectEqual(recovered.getState().sessions.map(\.key), ["codex::task"])
            try expect(recovered.getState().pinWarning != nil)
            recovered.removeSession(key: "codex::task")
            try expectEqual(recovered.getState().sessions.count, 1)
            try expectEqual(try Data(contentsOf: url), partial)
        }
    }

    private static func terminalWinsDuringDesktopLookup() throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let sid = "11111111-2222-3333-4444-555555555555"
        let paneID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let store = StateStore(findDesktopTarget: { _, _, _ in
            started.signal()
            _ = release.wait(timeout: .now() + 3)
            returned.signal()
            return .claudeDesktop(id: "local_\(sid)")
        })
        let key = "claude-code::\(sid)"
        store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: sid))
        try expectEqual(started.wait(timeout: .now() + 3), .success)
        store.ingest(RawIncomingEvent(agent: .claudeCode, type: .toolUse, sessionId: sid,
                                      terminal: TerminalPayload(kind: "ghostty", id: paneID), terminalProvided: true))
        release.signal()
        try expectEqual(returned.wait(timeout: .now() + 3), .success)

        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let target = await store.resolveSessionDestination(key: key, refresh: true)
            if target == .ghostty(id: paneID) { done.signal() }
        }
        try expectEqual(done.wait(timeout: .now() + 3), .success)
        try expectEqual(store.getJumpTarget(key: key), .ghostty(id: paneID))
        try expectEqual(started.wait(timeout: .now()), .timedOut)
    }
}
