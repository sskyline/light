import Foundation
@testable import LightCore

enum NavigationRequestTests {
    @MainActor static let allTests: [LightTest] = [
        ("Navigation.desktopIndexSharesConcurrentQueries", desktopIndexSharesConcurrentQueries),
        ("Navigation.onlyConfirmsDisplayedApprovals", onlyConfirmsDisplayedApprovals),
        ("Navigation.reopenedPaneCannotReplaceNewHost", reopenedPaneCannotReplaceNewHost),
        ("Navigation.reusedKeyInvalidatesRequest", reusedKeyInvalidatesRequest),
        ("Navigation.manyChatsInSameWorkspace", manyChatsInSameWorkspace),
        ("Navigation.copyOnlyKnownSessionUUIDs", copyOnlyKnownSessionUUIDs),
        ("Navigation.terminalValidationAndExplicitDetach", terminalValidationAndExplicitDetach)
    ]

    private static func desktopIndexSharesConcurrentQueries() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("light-lookup-\(UUID().uuidString)")
        let org = support.appendingPathComponent("Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: org, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let ids = (0..<32).map { _ in UUID().uuidString.lowercased() }
        let lookup = ClaudeDesktopLookup(appSupport: support.path)
        func write(_ localID: String, _ id: String, archived: Bool = false) throws {
            let json: [String: Any] = ["sessionId": localID, "cliSessionId": id, "isArchived": archived]
            try JSONSerialization.data(withJSONObject: json).write(to: org.appendingPathComponent(localID + ".json"))
        }
        for id in ids { try write("local_" + id, id) }
        let failures = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: ids.count) { i in
            if lookup.findLocalSessionId(cliId: ids[i]) != "local_" + ids[i] { failures.signal() }
        }
        try expectEqual(failures.wait(timeout: .now()), .timedOut)
        try expectEqual(lookup.scans, 1)
        try write("local_duplicate", ids[0])
        try expect(lookup.findLocalSessionId(cliId: ids[0], refresh: true) == nil, "Ambiguous desktop match")
        try write("local_duplicate", ids[0], archived: true)
        try expectEqual(lookup.findLocalSessionId(cliId: ids[0], refresh: true), "local_" + ids[0])
        try expectEqual(lookup.scans, 3)
    }

    private static func onlyConfirmsDisplayedApprovals() throws {
        let store = StateStore()
        let id = UUID().uuidString.lowercased()
        func denial(_ message: String) {
            store.ingest(RawIncomingEvent(agent: .codex, type: .autoApprovalFailed, sessionId: id, message: message))
        }
        denial("visible")
        let session = try require(store.getState().sessions.first)
        denial("queued while clicking")
        let request = try require(store.navigationRequest(for: session))
        denial("arrived during jump")
        try expect(store.finishNavigation(request, acknowledge: true))
        let current = try require(store.getState().sessions.first)
        try expectEqual(current.unreadApprovals?.compactMap(\.message), ["arrived during jump", "queued while clicking"])
        let next = try require(store.navigationRequest(for: current))
        try expect(store.finishNavigation(next, acknowledge: false))
        try expectEqual(store.getState().sessions.first?.unreadApprovals?.count, 2)
    }

    private static func reopenedPaneCannotReplaceNewHost() throws {
        let store = StateStore()
        let id = UUID().uuidString.lowercased()
        let before = UUID().uuidString
        let newHost = UUID().uuidString
        let lateReply = UUID().uuidString
        store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id,
                                      terminal: TerminalPayload(kind: "ghostty", id: before)))
        let session = try require(store.getState().sessions.first)
        let request = try require(store.navigationRequest(for: session))
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let navigator = SessionNavigator(store: store, presence: PresenceWatcher(),
                                         configuration: RuntimeConfiguration(environment: [:])) { command, args, _ in
            try expectEqual(command, "/usr/bin/osascript")
            try expect(args.contains(before))
            try expect(args.last?.contains(id) == true)
            entered.signal()
            _ = release.wait(timeout: .now() + 4)
            return "reopened:" + lateReply
        }
        Task.detached {
            let response = await navigator.open(request)
            if response.opened { done.signal() }
        }
        try expectEqual(entered.wait(timeout: .now() + 3), .success)
        store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: id,
                                      terminal: TerminalPayload(kind: "ghostty", id: newHost)))
        release.signal()
        try expectEqual(done.wait(timeout: .now() + 3), .success)
        try expect(!store.finishNavigation(request, acknowledge: true))
        try expectEqual(store.getJumpTarget(key: session.key), .ghostty(id: newHost))
    }

    private static func reusedKeyInvalidatesRequest() throws {
        let store = StateStore()
        let id = UUID().uuidString.lowercased()
        let first = RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id,
                                      terminal: TerminalPayload(kind: "ghostty", id: id))
        store.ingest(first)
        let session = try require(store.getState().sessions.first)
        let request = try require(store.navigationRequest(for: session))
        store.removeSession(key: session.key)
        store.ingest(first)
        store.remember(.ghostty(id: UUID().uuidString), for: request)
        try expect(!store.isCurrent(request))
        try expect(store.navigationContext(request) == nil)
        try expectEqual(store.getJumpTarget(key: session.key), .ghostty(id: id))
    }

    private static func manyChatsInSameWorkspace() throws {
        let store = StateStore()
        let ids = (0..<24).map { _ in "12345678-aaaa-bbbb-cccc-" + UUID().uuidString.suffix(12).lowercased() }
        for id in ids {
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id, cwd: "/tmp"))
        }
        let rows = store.getState().sessions
        try expectEqual(rows.count, ids.count)
        for row in rows {
            let request = try require(store.navigationRequest(for: row))
            let context = try require(store.navigationContext(request))
            let id = try require(ids.first { "codex::" + $0 == row.key })
            try expectEqual(row.sessionUUID, id)
            try expectEqual(context.target, .codex(id: id))
            try expectEqual(context.resume, ResumeSpec(agent: .codex, sessionId: id, cwd: "/tmp"))
        }
    }

    private static func copyOnlyKnownSessionUUIDs() throws {
        let store = StateStore()
        let uuid = UUID().uuidString
        store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: uuid))
        var row = try require(store.getState().sessions.first)
        try expectEqual(row.sessionUUID, uuid.lowercased())
        try expect(row.sessionId != row.sessionUUID)
        row.key = "codex::" + uuid
        try expect(row.sessionUUID == nil)
        row.key = "claude-code::custom-id"
        try expect(row.sessionUUID == nil)
        row.key = "claude-code::default"
        try expect(row.sessionUUID == nil)
    }

    private static func terminalValidationAndExplicitDetach() throws {
        let store = StateStore()
        let id = UUID().uuidString.lowercased()
        let key = "codex::" + id
        let owner = "session:" + UUID().uuidString.lowercased()
        let block = "block:" + UUID().uuidString.lowercased()
        store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id,
                                      terminal: TerminalPayload(kind: "rex", id: block, session: owner)))
        store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: id,
                                      terminal: TerminalPayload(kind: "rex", id: block)))
        store.ingest(RawIncomingEvent(agent: .codex, type: .toolResult, sessionId: id))
        try expectEqual(store.getJumpTarget(key: key), .rex(session: owner, id: block))
        store.updateJumpTarget(key: key, jump: .codex(id: UUID().uuidString))
        store.updateJumpTarget(key: key, jump: .ghostty(id: "bad"))
        try expectEqual(store.getJumpTarget(key: key), .rex(session: owner, id: block))
        store.ingest(RawIncomingEvent(agent: .codex, type: .toolResult, sessionId: id, terminalProvided: true))
        try expectEqual(store.getJumpTarget(key: key), .codex(id: id))
    }
}
