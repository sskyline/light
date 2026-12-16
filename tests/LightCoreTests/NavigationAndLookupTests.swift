import Foundation
import SQLite3
import Network
@testable import LightCore

enum NavigationAndLookupTests {
    static let allTests: [(String, () throws -> Void)] = [
        ("Navigation.shellQuoteAndBuildResumeCommand", shellQuoteAndBuildResumeCommand),
        ("Navigation.antigravityFallsBackToApp", antigravityFallsBackToApp),
        ("Navigation.paseoOpensMatchingSession", paseoOpensMatchingSession),
        ("Navigation.paseoIndexCoalescesConcurrentScans", paseoIndexCoalescesConcurrentScans),
        ("Navigation.forcedRefreshOverridesInFlightLookupAndPublishes", forcedRefreshOverridesInFlightLookupAndPublishes),
        ("RexNavigation.focusesLiveBlock", rexNavigationFocusesLiveBlock),
        ("RexNavigation.resolvesBlockOnlyTarget", resolvesBlockOnlyTarget),
        ("RexNavigation.reopensMissingBlockWithResumeCommand", rexNavigationReopensMissingBlockWithResumeCommand),
        ("RexNavigation.checksClaudeSessionBeforeFocus", rexChecksClaudeSessionBeforeFocus),
        ("RexNavigation.findsMovedClaudeOrOffersRestore", findsMovedClaudeOrOffersRestore),
        ("RexNavigation.codexThreadRouting", codexThreadRouting),
        ("SQLite.codexOriginatorAndGuardianDenial", nativeSQLiteCodexOriginatorAndGuardianDenial),
        ("AppPresence.probeAndMarkNotInstalled", appPresenceWatcherProbeAndMarkNotInstalled),
        ("AppPresence.concurrentUpdatesPreserveAllMarks", appPresenceConcurrentUpdatesPreserveAllMarks),
    ]

    static func shellQuoteAndBuildResumeCommand() throws {
        try expectEqual(SessionNavigation.shellQuote("simple"), "'simple'")
        try expectEqual(SessionNavigation.shellQuote("with space"), "'with space'")
        try expectEqual(SessionNavigation.shellQuote("a'b"), "'a'\\''b'")

        let claude = SessionNavigation.buildResumeCommand(
            ResumeSpec(agent: .claudeCode, sessionId: "11111111-2222-3333-4444-555555555555", cwd: "/tmp"),
            dirExists: { $0 == "/tmp" }
        )
        try expectEqual(claude?.argv ?? [], ["claude", "--resume", "11111111-2222-3333-4444-555555555555"])
        try expectEqual(claude?.cwd, "/tmp")

        let codex = SessionNavigation.buildResumeCommand(
            ResumeSpec(agent: .codex, sessionId: "22222222-2222-3333-4444-555555555555", cwd: "/nonexistent"),
            dirExists: { _ in false }
        )
        try expectEqual(codex?.argv ?? [], ["codex", "resume", "22222222-2222-3333-4444-555555555555"])
        try expect(codex?.cwd == nil)
    }

    static func antigravityFallsBackToApp() throws {
        let id = UUID().uuidString.lowercased()
        let key = "antigravity::" + id
        for installed in [true, false] {
            let store = StateStore(isDesktopInstalled: { $0 == .antigravity && installed })
            store.ingest(RawIncomingEvent(agent: .antigravity, type: .userPrompt, sessionId: id))
            try expectEqual(store.getState().sessions.first?.jumpTarget, installed ? .antigravityApp : nil)
            try expectEqual(store.getJumpTarget(key: key), installed ? .antigravityApp : nil)

            let block = "block:" + id
            store.ingest(RawIncomingEvent(agent: .antigravity, type: .toolResult, sessionId: id,
                                          terminal: TerminalPayload(kind: "rex", id: block), terminalProvided: true))
            try expectEqual(store.getJumpTarget(key: key), .rex(session: nil, id: block))
        }
        let result = try SessionNavigation.openOrReopenJumpTarget(.antigravityApp, exec: { executable, args, _ in
            try expectEqual(executable, "/usr/bin/open")
            try expectEqual(args, ["-b", "com.google.antigravity"])
            return ""
        })
        try expect(result.opened && !result.reopened)
    }

    static func paseoOpensMatchingSession() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let records = home.appendingPathComponent(".paseo/agents/project")
        try fileManager.createDirectory(at: records, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: home) }
        let server = "srv_local"
        let agentId = UUID().uuidString.lowercased()
        let sessionId = UUID().uuidString.lowercased()
        let key = "codex::" + sessionId
        let record = records.appendingPathComponent(agentId + ".json")
        try (server + "\n").write(to: home.appendingPathComponent(".paseo/server-id"), atomically: true, encoding: .utf8)
        func writeRecord(archivedAt: String?) throws {
            var fields: [String: Any] = [
                "id": agentId,
                "persistence": ["provider": "codex", "sessionId": sessionId.uppercased()]
            ]
            fields["archivedAt"] = archivedAt
            try JSONSerialization.data(withJSONObject: fields).write(to: record, options: .atomic)
        }
        try writeRecord(archivedAt: nil)

        let lookup = PaseoDestinationLookup(homeDir: home.path)
        let target = JumpTarget.paseo(serverId: server, id: agentId)
        try expectEqual(lookup.lookup(agent: .codex, sessionId: sessionId), target)
        try expect(lookup.lookup(agent: .claudeCode, sessionId: sessionId) == nil)

        // Malformed JSON is ignored, Claude provider matches positively, and duplicate agentId for same session returns nil.
        try "{not json".write(to: records.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)
        let claudeAgentId = UUID().uuidString.lowercased()
        let claudeSessionId = UUID().uuidString.lowercased()
        let claudeRecord: [String: Any] = [
            "id": claudeAgentId,
            "persistence": ["provider": "claude", "sessionId": claudeSessionId]
        ]
        try JSONSerialization.data(withJSONObject: claudeRecord)
            .write(to: records.appendingPathComponent(claudeAgentId + ".json"), options: .atomic)
        let dupSessionId = UUID().uuidString.lowercased()
        for dupAgent in [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()] {
            let dup: [String: Any] = [
                "id": dupAgent,
                "persistence": ["provider": "codex", "sessionId": dupSessionId]
            ]
            try JSONSerialization.data(withJSONObject: dup)
                .write(to: records.appendingPathComponent(dupAgent + ".json"), options: .atomic)
        }
        try expectEqual(lookup.lookup(agent: .claudeCode, sessionId: claudeSessionId, refresh: true), .paseo(serverId: server, id: claudeAgentId))
        try expect(lookup.lookup(agent: .codex, sessionId: dupSessionId) == nil)

        // Custom PASEO_HOME with ~/ expansion resolves properly.
        let customRecords = home.appendingPathComponent("custom-paseo/agents")
        try fileManager.createDirectory(at: customRecords, withIntermediateDirectories: true)
        try "srv_custom\n".write(to: home.appendingPathComponent("custom-paseo/server-id"), atomically: true, encoding: .utf8)
        try JSONSerialization.data(withJSONObject: claudeRecord)
            .write(to: customRecords.appendingPathComponent(claudeAgentId + ".json"), options: .atomic)
        let customLookup = PaseoDestinationLookup(homeDir: home.path, paseoHome: "~/custom-paseo")
        try expectEqual(customLookup.lookup(agent: .claudeCode, sessionId: claudeSessionId), .paseo(serverId: "srv_custom", id: claudeAgentId))

        let result = try SessionNavigation.openOrReopenJumpTarget(target, exec: { executable, args, _ in
            try expectEqual(executable, "/usr/bin/open")
            try expectEqual(args, ["-b", "sh.paseo.desktop", "paseo://h/\(server)/agent/\(agentId)"])
            return ""
        })
        try expect(result.opened)

        final class InstalledBox: @unchecked Sendable { var paseo = true }
        let installedBox = InstalledBox()
        let store = StateStore(
            findDesktopTarget: { agent, id, refresh in
                lookup.lookup(agent: agent, sessionId: id, refresh: refresh.isForced, batchToken: refresh.batchToken)
            },
            isDesktopInstalled: { app in app == .paseo ? installedBox.paseo : true }
        )
        store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: sessionId))
        func expectDestination(_ expected: JumpTarget) throws {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                _ = await store.resolveSessionDestination(key: key, refresh: true)
                done.signal()
            }
            try expectEqual(done.wait(timeout: .now() + 3), .success)
            try expectEqual(store.getJumpTarget(key: key), expected)
            try expectEqual(store.getState().sessions.first?.jumpTarget, expected.kind)
        }
        try expectDestination(target)

        // When Paseo is marked uninstalled, Codex falls back to .codex immediately.
        installedBox.paseo = false
        try expectEqual(store.getJumpTarget(key: key), .codex(id: sessionId))
        installedBox.paseo = true
        try expectEqual(store.getJumpTarget(key: key), target)

        try writeRecord(archivedAt: "2026-12-03T00:00:00Z")
        try expectDestination(.codex(id: sessionId))

        // Claude session migrating from .claudeDesktop to .paseo, plus pinned restart recovery.
        let pinFile = home.appendingPathComponent("pinned.json").path
        final class ClaudePhase: @unchecked Sendable { var usePaseo = false }
        let phase = ClaudePhase()
        let claudeKey = "claude-code::" + claudeSessionId
        let claudeDesktopTarget = JumpTarget.claudeDesktop(id: "local_" + claudeSessionId)
        let migrationStore = StateStore(
            findDesktopTarget: { agent, id, refresh in
                if phase.usePaseo, let paseo = lookup.lookup(agent: agent, sessionId: id, refresh: refresh.isForced, batchToken: refresh.batchToken) {
                    return paseo
                }
                return agent == .claudeCode && id == claudeSessionId ? claudeDesktopTarget : nil
            },
            pinnedFilePath: pinFile
        )
        migrationStore.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: claudeSessionId))
        func resolve(_ store: StateStore, key: String, refresh: Bool = true) throws -> JumpTarget? {
            let done = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var target: JumpTarget? }
            let box = Box()
            Task.detached {
                box.target = await store.resolveSessionDestination(key: key, refresh: refresh)
                done.signal()
            }
            try expectEqual(done.wait(timeout: .now() + 3), .success)
            return box.target
        }
        try expectEqual(try resolve(migrationStore, key: claudeKey), claudeDesktopTarget)
        phase.usePaseo = true
        try expectEqual(try resolve(migrationStore, key: claudeKey), .paseo(serverId: server, id: claudeAgentId))

        // Pin Claude session and restore in a fresh store -> automatically resolves Paseo on restore.
        try expect(migrationStore.setPinned(key: claudeKey, pinned: true))
        let restoredDone = DispatchSemaphore(value: 0)
        let restoredStore = StateStore(
            findDesktopTarget: { agent, id, refresh in
                lookup.lookup(agent: agent, sessionId: id, refresh: refresh.isForced, batchToken: refresh.batchToken)
            },
            pinnedFilePath: pinFile,
            onLookupCompleted: { completedKey in
                if completedKey == claudeKey { restoredDone.signal() }
            }
        )
        try expectEqual(restoredDone.wait(timeout: .now() + 3), .success)
        try expectEqual(restoredStore.getJumpTarget(key: claudeKey), .paseo(serverId: server, id: claudeAgentId))
    }

    static func paseoIndexCoalescesConcurrentScans() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let records = home.appendingPathComponent(".paseo/agents/proj")
        try fileManager.createDirectory(at: records, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: home) }
        try "srv_shared\n".write(to: home.appendingPathComponent(".paseo/server-id"), atomically: true, encoding: .utf8)

        let pairs: [(String, String)] = (0..<4).map { _ in (UUID().uuidString.lowercased(), UUID().uuidString.lowercased()) }
        for (agentId, sessionId) in pairs {
            let payload: [String: Any] = [
                "id": agentId,
                "persistence": ["provider": "codex", "sessionId": sessionId]
            ]
            try JSONSerialization.data(withJSONObject: payload)
                .write(to: records.appendingPathComponent(agentId + ".json"), options: .atomic)
        }

        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var scans = 0
            var blockNextCount = 1
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let waiterJoined = DispatchSemaphore(value: 0)
            func recordScan() {
                lock.lock()
                scans += 1
                let shouldBlock = blockNextCount > 0
                if shouldBlock { blockNextCount -= 1 }
                lock.unlock()
                if shouldBlock {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 3)
                }
            }
        }
        let gate = Gate()
        let lookup = PaseoDestinationLookup(
            homeDir: home.path,
            cacheTTL: 30,
            onScan: { gate.recordScan() },
            onWait: { gate.waiterJoined.signal() }
        )

        // 1) 4 concurrent cached lookups coalesce into 1 scan (deterministic via onWait).
        final class ResultsBox: @unchecked Sendable {
            let lock = NSLock()
            var found: [String: JumpTarget?] = [:]
        }
        let box = ResultsBox()
        let group = DispatchGroup()
        for (_, sessionId) in pairs {
            group.enter()
            DispatchQueue.global().async {
                let target = lookup.lookup(agent: .codex, sessionId: sessionId, refresh: false)
                box.lock.lock()
                box.found[sessionId] = target
                box.lock.unlock()
                group.leave()
            }
        }
        try expectEqual(gate.entered.wait(timeout: .now() + 3), .success)
        for _ in 0..<3 {
            try expectEqual(gate.waiterJoined.wait(timeout: .now() + 3), .success)
        }
        gate.release.signal()
        try expectEqual(group.wait(timeout: .now() + 3), .success)

        try expectEqual(gate.scans, 1)
        for (agentId, sessionId) in pairs {
            try expectEqual(box.found[sessionId] ?? nil, .paseo(serverId: "srv_shared", id: agentId))
        }

        // 2) Cached hit does not rescan.
        _ = lookup.lookup(agent: .codex, sessionId: pairs[0].1, refresh: false)
        try expectEqual(gate.scans, 1)

        // 3) Multiple forced callers B & C joining an in-flight non-forced scan A share ONE subsequent forced scan.
        let shortGate = Gate()
        shortGate.blockNextCount = 2 // block normal scan A, then block forced scan B
        let shortLookup = PaseoDestinationLookup(
            homeDir: home.path,
            cacheTTL: 0,
            onScan: { shortGate.recordScan() },
            onWait: { shortGate.waiterJoined.signal() }
        )
        let overlapGroup = DispatchGroup()
        overlapGroup.enter()
        DispatchQueue.global().async {
            _ = shortLookup.lookup(agent: .codex, sessionId: pairs[0].1, refresh: false)
            overlapGroup.leave()
        }
        try expectEqual(shortGate.entered.wait(timeout: .now() + 3), .success)

        // Launch two forced callers B & C while normal scan A is blocked.
        for idx in [1, 2] {
            overlapGroup.enter()
            DispatchQueue.global().async {
                _ = shortLookup.lookup(agent: .codex, sessionId: pairs[idx].1, refresh: true)
                overlapGroup.leave()
            }
        }
        try expectEqual(shortGate.waiterJoined.wait(timeout: .now() + 3), .success)
        try expectEqual(shortGate.waiterJoined.wait(timeout: .now() + 3), .success)

        // Release A -> one of B/C starts forced scan, the other waits and shares it.
        shortGate.release.signal()
        try expectEqual(shortGate.entered.wait(timeout: .now() + 3), .success)
        shortGate.release.signal()
        try expectEqual(overlapGroup.wait(timeout: .now() + 3), .success)
        try expectEqual(shortGate.scans, 2)

        // 4) Batch refresh: delayed tasks with the same batchToken reuse the completed batch scan.
        gate.lock.lock()
        gate.blockNextCount = 0
        gate.lock.unlock()
        _ = lookup.lookup(agent: .codex, sessionId: pairs[0].1, refresh: true, batchToken: 1)
        try expectEqual(gate.scans, 2)
        // Late-starting sessions in the same batch (even sequentially after scan #2 finished) do NOT rescan.
        for idx in 1..<pairs.count {
            let found = lookup.lookup(agent: .codex, sessionId: pairs[idx].1, refresh: true, batchToken: 1)
            try expectEqual(found, .paseo(serverId: "srv_shared", id: pairs[idx].0))
        }
        try expectEqual(gate.scans, 2)
        // Next batch token triggers exactly one fresh scan.
        _ = lookup.lookup(agent: .codex, sessionId: pairs[0].1, refresh: true, batchToken: 2)
        try expectEqual(gate.scans, 3)
    }

    static func forcedRefreshOverridesInFlightLookupAndPublishes() throws {
        let sessionId = UUID().uuidString.lowercased()
        let key = "codex::" + sessionId
        let paseoTarget = JumpTarget.paseo(serverId: "srv", id: UUID().uuidString.lowercased())

        final class Control: @unchecked Sendable {
            let lock = NSLock()
            var codexInstalled = false
            var normalReturns: JumpTarget? = nil
            var forcedReturns: JumpTarget? = nil
            var blockForcedOnce = false
            let normalEntered = DispatchSemaphore(value: 0)
            let releaseNormal = DispatchSemaphore(value: 0)
            let forcedEntered = DispatchSemaphore(value: 0)
            let releaseForced = DispatchSemaphore(value: 0)
            let joined = DispatchSemaphore(value: 0)
            let completed = DispatchSemaphore(value: 0)
            var forcedCalls = 0
            var lastPublishedByKey: [String: JumpTargetKind?] = [:]
        }
        let ctrl = Control()

        let rexSession = UUID().uuidString.lowercased()
        let rexKey = "codex::" + rexSession
        let store = StateStore(
            findDesktopTarget: { _, _, refresh in
                if !refresh.isForced {
                    ctrl.lock.lock()
                    let res = ctrl.normalReturns
                    ctrl.lock.unlock()
                    ctrl.normalEntered.signal()
                    _ = ctrl.releaseNormal.wait(timeout: .now() + 3)
                    return res
                }
                ctrl.lock.lock()
                ctrl.forcedCalls += 1
                let shouldBlock = ctrl.blockForcedOnce
                ctrl.blockForcedOnce = false
                let res = ctrl.forcedReturns
                ctrl.lock.unlock()
                if shouldBlock {
                    ctrl.forcedEntered.signal()
                    _ = ctrl.releaseForced.wait(timeout: .now() + 3)
                }
                return res
            },
            isDesktopInstalled: { app in
                ctrl.lock.lock()
                defer { ctrl.lock.unlock() }
                if app == .codex { return ctrl.codexInstalled }
                return true
            },
            onLookupJoined: { joinedKey in
                if joinedKey == key { ctrl.joined.signal() }
            },
            onLookupCompleted: { completedKey in
                if completedKey == rexKey { ctrl.completed.signal() }
            }
        )
        store.onStateChanged = { snapshot in
            ctrl.lock.lock()
            for s in snapshot.sessions {
                ctrl.lastPublishedByKey[s.key] = s.jumpTarget
            }
            ctrl.lock.unlock()
        }

        func drainPublished(key: String, expecting expected: JumpTargetKind?) throws {
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline {
                ctrl.lock.lock()
                let current = ctrl.lastPublishedByKey[key] ?? nil
                ctrl.lock.unlock()
                if current == expected { return }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            ctrl.lock.lock()
            let actual = ctrl.lastPublishedByKey[key] ?? nil
            ctrl.lock.unlock()
            try expectEqual(actual, expected)
        }

        // 1) Codex initially uninstalled -> published jumpTarget is nil while normal lookup A is blocked.
        store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: sessionId))
        try expectEqual(ctrl.normalEntered.wait(timeout: .now() + 3), .success)
        try expect(store.getState().sessions.first?.jumpTarget == nil)

        // 2) Install state flips to installed and forced refresh B deterministically joins in-flight A.
        ctrl.lock.lock()
        ctrl.codexInstalled = true
        ctrl.lock.unlock()

        let forcedDone = DispatchSemaphore(value: 0)
        final class TargetBox: @unchecked Sendable { var value: JumpTarget? }
        let resultBox = TargetBox()
        Task.detached {
            resultBox.value = await store.resolveSessionDestination(key: key, refresh: true)
            forcedDone.signal()
        }
        try expectEqual(ctrl.joined.wait(timeout: .now() + 3), .success)
        ctrl.releaseNormal.signal()

        try expectEqual(forcedDone.wait(timeout: .now() + 3), .success)
        try expectEqual(resultBox.value, .codex(id: sessionId))
        try expectEqual(ctrl.forcedCalls, 1)
        try drainPublished(key: key, expecting: .codex)

        // 3) destinationGeneration bump while a forced lookup is in flight causes retry to pick up updated target.
        // The first forced lookup captures nil BEFORE blocking; only a retry after the generation bump can see paseoTarget.
        ctrl.lock.lock()
        let forcedBeforeGen = ctrl.forcedCalls
        ctrl.blockForcedOnce = true
        ctrl.forcedReturns = nil
        ctrl.lock.unlock()
        let genDone = DispatchSemaphore(value: 0)
        Task.detached {
            resultBox.value = await store.resolveSessionDestination(key: key, refresh: true)
            genDone.signal()
        }
        try expectEqual(ctrl.forcedEntered.wait(timeout: .now() + 3), .success)
        ctrl.lock.lock()
        ctrl.forcedReturns = paseoTarget
        ctrl.lock.unlock()
        store.refreshAllDestinations()
        ctrl.releaseForced.signal()
        try expectEqual(genDone.wait(timeout: .now() + 3), .success)
        try expectEqual(resultBox.value, paseoTarget)
        ctrl.lock.lock()
        let forcedAfterGen = ctrl.forcedCalls
        ctrl.lock.unlock()
        try expect(forcedAfterGen >= forcedBeforeGen + 2)
        try drainPublished(key: key, expecting: .paseo)

        // 4) Terminal jump arriving mid-lookup wins even when the delayed normal lookup actually returns Paseo.
        ctrl.lock.lock()
        ctrl.normalReturns = paseoTarget
        ctrl.lock.unlock()

        store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: rexSession))
        try expectEqual(ctrl.normalEntered.wait(timeout: .now() + 3), .success)
        let blockId = "block:" + UUID().uuidString.lowercased()
        store.ingest(RawIncomingEvent(
            agent: .codex,
            type: .toolUse,
            sessionId: rexSession,
            terminal: TerminalPayload(kind: "rex", id: blockId),
            terminalProvided: true
        ))
        ctrl.releaseNormal.signal()
        try expectEqual(ctrl.completed.wait(timeout: .now() + 3), .success)
        try expectEqual(store.getJumpTarget(key: rexKey), .rex(session: nil, id: blockId))
        try drainPublished(key: rexKey, expecting: .rex)
    }

    static func rexNavigationFocusesLiveBlock() throws {
        final class CallsBox: @unchecked Sendable { var calls: [[String]] = [] }
        let box = CallsBox()
        let res = try RexNavigation.openOrReopenPane(
            session: "session:11111111-2222-3333-4444-555555555555",
            block: "block:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            cli: "/usr/local/bin/rex",
            exec: { _, args, _ in
                box.calls.append(args)
                if args.contains("client") {
                    return #"{"clients":[{"client_id":"client:11111111-2222-3333-4444-555555555555","connection_state":"connected","info":{"kind":"app","platform":"macos"},"principal":{"transport":"unix"}}]}"#
                }
                if args.contains("inspect") {
                    return #"{"session_id":"session:11111111-2222-3333-4444-555555555555","block":{"block_id":"block:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","window_id":"window:11111111-2222-3333-4444-555555555555"}}"#
                }
                return "{}"
            }
        )
        try expect(!res.reopened)
        try expectEqual(res.id, "block:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        try expect(box.calls.contains(where: { $0.contains("focus") }))
    }

    static func resolvesBlockOnlyTarget() throws {
        let uuid = "11111111-2222-3333-4444-555555555555"
        let block = "block:" + uuid
        let owner = "session:" + uuid
        let window = "window:" + uuid
        let target = JumpTarget.rex(session: nil, id: block)
        let restored = try JSONDecoder().decode(JumpTarget.self, from: JSONEncoder().encode(target))
        try expectEqual(SessionNavigation.validatePersistedJump(agent: .claudeCode, target: restored), target)
        var remembered: JumpTarget?
        let result = try SessionNavigation.openOrReopenJumpTarget(target, exec: { executable, args, _ in
            if args.contains("client") {
                return #"{"clients":[{"client_id":"client:\#(uuid)","connection_state":"connected","info":{"kind":"app","platform":"macos"},"principal":{"transport":"unix"}}]}"#
            }
            if args.contains("inspect") {
                try expectEqual(Array(args.dropFirst(3)), ["block", "inspect", block, "-s", block, "--json"])
                return #"{"session_id":"\#(owner)","block":{"block_id":"\#(block)","window_id":"\#(window)"}}"#
            }
            if args.contains("focus") {
                try expectEqual(Array(args.dropFirst(3)), ["block", "focus", block, "-s", owner, "-w", window])
            } else if executable != "/usr/bin/open" {
                try expect(args.contains("session.select") && args.contains("session_id=" + owner))
            }
            return "{}"
        }, rexCli: "rex", onTargetUpdated: { remembered = $0 })
        try expect(result.opened && !result.reopened)
        try expectEqual(remembered, .rex(session: owner, id: block))
    }

    static func rexNavigationReopensMissingBlockWithResumeCommand() throws {
        var updatedPane: (session: String, id: String)?
        let res = try RexNavigation.openOrReopenPane(
            session: "session:11111111-2222-3333-4444-555555555555",
            block: "block:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            resumeArgv: ["claude", "--resume", "11111111-2222-3333-4444-555555555555"],
            resumeCwd: "/tmp",
            cli: "/usr/local/bin/rex",
            exec: { _, args, _ in
                if args.contains("client") {
                    return #"{"clients":[{"client_id":"client:11111111-2222-3333-4444-555555555555","connection_state":"connected","info":{"kind":"app","platform":"macos"},"principal":{"transport":"unix"}}]}"#
                }
                if args.contains("inspect") {
                    throw NavigationError("block not found")
                }
                if args.contains("ls") {
                    if args.contains("block") { return #"{"blocks":[]}"# }
                    return #"{"sessions":[{"session_id":"session:11111111-2222-3333-4444-555555555555"}]}"#
                }
                if args.contains("new") {
                    return #"{"window_id":"window:11111111-2222-3333-4444-555555555555","block_ids":["block:bbbbbbbb-cccc-dddd-eeee-ffffffffffff"]}"#
                }
                return "{}"
            },
            onPaneReopened: { pane in
                updatedPane = pane
            }
        )
        try expect(res.reopened)
        try expectEqual(res.id, "block:bbbbbbbb-cccc-dddd-eeee-ffffffffffff")
        try expectEqual(updatedPane?.id, "block:bbbbbbbb-cccc-dddd-eeee-ffffffffffff")
    }

    static func rexChecksClaudeSessionBeforeFocus() throws {
        let fm = FileManager.default
        let config = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let records = config.appendingPathComponent("sessions")
        try fm.createDirectory(at: records, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: config) }

        let target = "11111111-2222-3333-4444-555555555555"
        let other = "22222222-3333-4444-5555-666666666666"
        let session = "session:" + target
        let oldBlock = "block:" + target
        let newBlock = "block:" + other
        let claude = #"{"pid":31,"name":"2.1.331","invoked_path":"/bin/claude"}"#
        let shell = #"{"pid":12,"name":"zsh"}"#
        let make = #"{"pid":28,"name":"gnumake"}"#

        func process(_ foreground: String, _ parents: [String]) -> String {
            #"{"foreground":\#(foreground),"ancestors":[\#(parents.joined(separator: ","))]}"#
        }
        let childOnly = #"{"last_exit":null,"child":{"pid":10,"name":"login"}}"#
        let noForeground = "10 1 10 99 /usr/bin/login\n12 10 12 99 -zsh\n28 12 28 99 /usr/bin/make"
        let liveClaude = "10 1 10 31 /usr/bin/login\n12 10 12 31 -zsh\n31 12 31 31 claude"
        let toolRunning = "10 1 10 28 login\n12 10 12 28 zsh\n31 12 31 28 claude\n28 31 28 28 make"
        let backgroundClaude = "10 1 10 28 login\n12 10 12 28 zsh\n31 12 31 28 claude\n28 12 28 28 make"
        let cases: [(String, String?, String, Bool?)] = [
            (process(claude, [shell]), nil, target, false),
            (process(make, [claude, shell]), nil, target, false),
            (process(claude, [shell]), nil, other, true),
            (process(make, [shell]), nil, target, true),
            (process(shell, []), nil, target, true),
            (process(claude, [shell]), nil, "", nil),
            (childOnly, noForeground, target, true),
            (childOnly, liveClaude, target, false),
            (childOnly, liveClaude, other, true),
            (childOnly, toolRunning, target, false),
            (childOnly, backgroundClaude, target, true),
            (childOnly, "12 1 12 12 -zsh", target, nil)
        ]
        for (processJSON, ttyListing, registered, shouldReopen) in cases {
            let file = records.appendingPathComponent("31.json")
            try Data(#"{"pid":31,"sessionId":"\#(registered)"}"#.utf8).write(to: file)
            final class Calls: @unchecked Sendable { var runs: [[String]] = []; var sends: [[String]] = []; var focused: [String] = [] }
            let calls = Calls()
            do {
                let result = try SessionNavigation.openOrReopenJumpTarget(
                    .rex(session: session, id: oldBlock),
                    resume: ResumeSpec(agent: .claudeCode, sessionId: target, cwd: "/tmp"),
                    exec: { executable, args, _ in
                        if executable == "/bin/ps" {
                            let listing = try require(ttyListing)
                            if args == ["-p", "10", "-o", "tty="] { return " ttys009\n" }
                            try expectEqual(args, ["-t", "ttys009", "-o", "pid=,ppid=,pgid=,tpgid=,comm="])
                            return listing
                        }
                        if args.contains("client") {
                            return #"{"clients":[{"client_id":"client:\#(target)","connection_state":"connected","info":{"kind":"app","platform":"macos"},"principal":{"transport":"unix"}}]}"#
                        }
                        if args.contains("inspect") {
                            return #"{"session_id":"\#(session)","block":{"block_id":"\#(oldBlock)","window_id":"window:\#(target)"}}"#
                        }
                        if args.last == "process" {
                            try expectEqual(Array(args.suffix(7)), ["block", "call", "-s", session, "-b", oldBlock, "process"])
                            return processJSON
                        }
                        if args.contains("ls") {
                            if args.contains("block") { return #"{"blocks":[]}"# }
                            return #"{"sessions":[{"session_id":"\#(session)"}]}"#
                        }
                        if args.contains("send") { calls.sends.append(args) }
                        if args.contains("new") {
                            calls.runs.append(args)
                            return #"{"window_id":"window:\#(other)","block_ids":["\#(newBlock)"]}"#
                        }
                        if let index = args.firstIndex(of: "focus") { calls.focused.append(args[index + 1]) }
                        return ""
                    },
                    rexCli: "rex", claudeConfigDir: config.path
                )
                let reopen = try require(shouldReopen)
                try expectEqual(result.reopened, reopen)
                try expectEqual(result.updatedTarget, reopen ? .rex(session: session, id: newBlock) : nil)
                try expectEqual(calls.focused, [reopen ? newBlock : oldBlock])
                try expectEqual(calls.runs.map { Array($0.dropFirst(3)) },
                                reopen ? [["window", "new", "-s", session, "--json", "-c", "/tmp"]] : [])
                try expectEqual(calls.sends.map { Array($0.dropFirst(3)) },
                                reopen ? [["send", "-s", session, "-w", "window:" + other, "-b", newBlock, "--",
                                           "'claude' '--resume' '\(target)'\r"]] : [])
            } catch is RexSessionLocationUnknown where shouldReopen == nil {
                try expect(calls.runs.isEmpty && calls.focused.isEmpty)
            }
        }
    }

    static func findsMovedClaudeOrOffersRestore() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let records = config.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: config) }
        let id = UUID().uuidString.lowercased()
        let original = "session:" + id
        let oldBlock = "block:" + id
        let otherID = UUID().uuidString.lowercased()
        let other = "session:" + otherID
        let moved = "block:" + otherID
        let window = "window:" + otherID
        try Data(#"{"pid":42,"sessionId":"\#(id)"}"#.utf8).write(to: records.appendingPathComponent("42.json"))

        for (live, allowRestore) in [(true, false), (true, true), (false, false), (false, true)] {
            final class Calls: @unchecked Sendable { var sends = 0; var focused: [String] = [] }
            let calls = Calls()
            var remembered: JumpTarget?
            do {
                let result = try SessionNavigation.openOrReopenJumpTarget(
                    .rex(session: original, id: oldBlock), resume: ResumeSpec(agent: .claudeCode, sessionId: id, cwd: nil),
                    exec: { _, args, _ in
                        if args.contains("client") {
                            return #"{"clients":[{"client_id":"client:\#(id)","connection_state":"connected","info":{"kind":"app","platform":"macos"},"principal":{"transport":"unix"}}]}"#
                        }
                        if args.contains("inspect") {
                            return #"{"session_id":"\#(original)","block":{"window_id":"\#(window)","block_id":"\#(oldBlock)"}}"#
                        }
                        if args.contains("ls") && args.contains("block") {
                            if args.contains(original) { return #"{"blocks":[]}"# }
                            return #"{"blocks":[{"creator_name":"com.superlogical.terminal","block_id":"\#(moved)","window_id":"\#(window)"}]}"#
                        }
                        if args.contains("ls") {
                            return #"{"sessions":[{"session_id":"\#(original)"},{"session_id":"\#(other)"}]}"#
                        }
                        if args.last == "process" {
                            if args.contains(oldBlock) { return "{}" }
                            return live ? #"{"foreground":{"pid":42,"name":"claude"},"ancestors":[]}"# : #"{"last_exit":{}}"#
                        }
                        if args.contains("new") {
                            return #"{"window_id":"\#(window)","block_ids":["\#(moved)"]}"#
                        }
                        if args.contains("send") { calls.sends += 1 }
                        if let index = args.firstIndex(of: "focus") { calls.focused.append(args[index + 1]) }
                        return ""
                    }, rexCli: "rex", claudeConfigDir: config.path, allowUnverifiedRestore: allowRestore,
                    onTargetUpdated: { remembered = $0 }
                )
                try expect(live || allowRestore)
                try expectEqual(result.reopened, !live)
                try expectEqual(remembered, .rex(session: live ? other : original, id: moved))
                try expectEqual(calls.focused, [moved])
                try expectEqual(calls.sends, live ? 0 : 1)
            } catch is RexSessionLocationUnknown {
                try expect(!live && !allowRestore)
                try expect(remembered == nil && calls.focused.isEmpty && calls.sends == 0)
            }
        }
    }

    static func codexThreadRouting() throws {
        enum Route { case original, moved, restore, unknown }
        let id = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        let session = "session:" + id, otherSession = "session:" + other
        let original = "block:" + id, moved = "block:" + other
        let created = "block:" + UUID().uuidString.lowercased()
        let window = "window:" + id
        let cli = #"{"child":{"pid":41,"name":"codex"},"foreground":{"pid":41,"name":"codex"}}"#
        let shell = #"{"foreground":{"pid":31,"name":"zsh"},"ancestors":[]}"#
        let secondCLI = #"{"foreground":{"pid":51,"name":"codex"},"ancestors":[]}"#
        func lock(pid: Int, parent: Int, thread: String) -> String {
            "p\(pid)\nR\(parent)\nf42\nn/tmp/test/thread-writer-locks/\(thread).lock\n"
        }
        let direct = lock(pid: 41, parent: 31, thread: id)
        let child = lock(pid: 42, parent: 41, thread: id)
        let different = lock(pid: 42, parent: 41, thread: other)
        let elsewhere = lock(pid: 52, parent: 51, thread: id)
        let cases: [(String, String, String?, Bool, Route)] = [
            (cli, shell, direct, false, .original),
            (cli, shell, child, false, .original),
            (cli, secondCLI, different + elsewhere, false, .moved),
            (cli, secondCLI, elsewhere, false, .moved),
            (cli, shell, different, false, .restore),
            (shell, shell, nil, false, .restore),
            (cli, shell, child + different, false, .unknown),
            (cli, shell, nil, false, .unknown),
            (cli, shell, "", true, .restore)
        ]
        for (first, second, locks, allowRestore, route) in cases {
            final class Calls: @unchecked Sendable {
                var snapshots = 0, tabs = 0
                var focused: [String] = [], sends: [[String]] = []
            }
            let calls = Calls()
            var remembered: JumpTarget?
            do {
                let result = try SessionNavigation.openOrReopenJumpTarget(
                    .rex(session: session, id: original), resume: ResumeSpec(agent: .codex, sessionId: id, cwd: "/tmp"),
                    exec: { exe, args, _ in
                        if exe == "/usr/sbin/lsof" {
                            calls.snapshots += 1
                            guard let locks else { throw NavigationError("unavailable") }
                            return locks
                        }
                        if args.contains("client") {
                            return #"{"clients":[{"client_id":"client:\#(id)","connection_state":"connected","info":{"kind":"app","platform":"macos"},"principal":{"transport":"unix"}}]}"#
                        }
                        if args.contains("inspect") {
                            return #"{"session_id":"\#(session)","block":{"window_id":"\#(window)","block_id":"\#(original)"}}"#
                        }
                        if args.contains("ls") && args.contains("block") {
                            let b = args.contains(otherSession) ? moved : original
                            return #"{"blocks":[{"creator_name":"com.superlogical.terminal","block_id":"\#(b)","window_id":"\#(window)"}]}"#
                        }
                        if args.contains("ls") {
                            return #"{"sessions":[{"session_id":"\#(session)"},{"session_id":"\#(otherSession)"}]}"#
                        }
                        if args.last == "process" { return args.contains(original) ? first : second }
                        if args.contains("new") {
                            calls.tabs += 1
                            try expectEqual(Array(args.dropFirst(3)), ["window", "new", "-s", session, "--json", "-c", "/tmp"])
                            return #"{"window_id":"\#(window)","block_ids":["\#(created)"]}"#
                        }
                        if args.contains("send") { calls.sends.append(Array(args.dropFirst(3))) }
                        if let index = args.firstIndex(of: "focus") { calls.focused.append(args[index + 1]) }
                        return ""
                    }, rexCli: "rex", allowUnverifiedRestore: allowRestore, onTargetUpdated: { remembered = $0 }
                )
                try expect(route != .unknown)
                try expectEqual(result.reopened, route == .restore)
                let block = route == .original ? original : (route == .moved ? moved : created)
                try expectEqual(calls.focused, [block])
                try expectEqual(remembered, route == .original ? nil : .rex(session: route == .moved ? otherSession : session, id: block))
            } catch is RexSessionLocationUnknown {
                try expect(route == .unknown && calls.focused.isEmpty && remembered == nil)
            }
            try expectEqual(calls.tabs, route == .restore ? 1 : 0)
            try expectEqual(calls.sends, route == .restore ? [["send", "-s", session, "-w", window, "-b", created, "--",
                                                               "'codex' 'resume' '\(id)'\r"]] : [])
            try expectEqual(calls.snapshots, first == shell && second == shell ? 0 : 1)
        }
    }

    static func nativeSQLiteCodexOriginatorAndGuardianDenial() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("light-sqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbPath = tmp.appendingPathComponent("state_5.sqlite").path

        let threadId = "11111111-2222-3333-4444-555555555555"
        let turnId = "22222222-2222-3333-4444-555555555555"

        var db: OpaquePointer?
        try expectEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let recordJSON = """
        {"reviewed_thread_id":"\(threadId)","reviewed_turn_id":"\(turnId)","status":"denied","decision":{"rationale":"unsafe shell command"}}
        """
        let schema = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, originator TEXT);
        INSERT INTO threads (id, originator) VALUES ('\(threadId)', 'Codex Desktop');
        CREATE TABLE guardian_review_feedback (id TEXT PRIMARY KEY, thread_id TEXT, record TEXT);
        INSERT INTO guardian_review_feedback (id, thread_id, record) VALUES ('rev-1', '\(threadId)', '\(recordJSON)');
        """
        try expectEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        let target = DesktopDestinationLookup.lookup(
            agent: .codex,
            id: threadId,
            refresh: true,
            codexDatabase: dbPath
        )
        try expectEqual(target, .codex(id: threadId))

        let denials = CodexReviewWatcher.readCodexDenials(databasePath: dbPath, turns: [threadId: turnId])
        try expectEqual(denials.count, 1)
        try expectEqual(denials[0].reason, "unsafe shell command")

        let deniedSem = DispatchSemaphore(value: 0)
        final class ReasonBox: @unchecked Sendable { var value = "" }
        let reasonBox = ReasonBox()

        let watcher = CodexReviewWatcher(dbPath: dbPath) { _, reason in
            reasonBox.value = reason ?? ""
            deniedSem.signal()
        }
        watcher.track(thread: threadId, turn: turnId, event: .userPrompt)
        try expectEqual(deniedSem.wait(timeout: .now() + 4), .success)
        watcher.stop()
        try expectEqual(reasonBox.value, "unsafe shell command")
    }

    static func appPresenceWatcherProbeAndMarkNotInstalled() throws {
        final class Box: @unchecked Sendable {
            var installed = Set(["com.openai.codex"])
            var observed: [PresenceState] = []
        }
        let box = Box()
        let watcher = PresenceWatcher(
            probeBundleInstalled: { box.installed.contains($0) },
            onChange: { state in box.observed.append(state) }
        )
        watcher.start()
        try expect(watcher.getState().isInstalled(.codex))
        try expect(!watcher.getState().isInstalled(.claudeCode))

        watcher.markNotInstalled(.codex)
        try expect(!watcher.getState().isInstalled(.codex))
        try expect(box.observed.count >= 2)
    }

    static func appPresenceConcurrentUpdatesPreserveAllMarks() throws {
        final class Control: @unchecked Sendable {
            let lock = NSLock()
            var blockProbe = false
            var observed: [PresenceState] = []
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
        }
        let ctrl = Control()
        let watcher = PresenceWatcher(
            probeBundleInstalled: { bundleID in
                if bundleID == SwitchTarget.codex.bundleID {
                    ctrl.lock.lock()
                    let shouldBlock = ctrl.blockProbe
                    ctrl.blockProbe = false
                    ctrl.lock.unlock()
                    if shouldBlock {
                        ctrl.entered.signal()
                        _ = ctrl.release.wait(timeout: .now() + 3)
                    }
                }
                return true
            },
            onChange: { state in
                ctrl.lock.lock()
                ctrl.observed.append(state)
                ctrl.lock.unlock()
            }
        )
        watcher.start()

        // Start a slow probe that returns true for all targets; while it is in flight, mark both codex & paseo missing.
        ctrl.lock.lock()
        ctrl.blockProbe = true
        ctrl.lock.unlock()

        let probeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            watcher.probeNow()
            probeDone.signal()
        }
        try expectEqual(ctrl.entered.wait(timeout: .now() + 3), .success)

        let marksGroup = DispatchGroup()
        for target in [SwitchTarget.codex, SwitchTarget.paseo] {
            marksGroup.enter()
            DispatchQueue.global().async {
                watcher.markNotInstalled(target)
                marksGroup.leave()
            }
        }
        try expectEqual(marksGroup.wait(timeout: .now() + 3), .success)

        ctrl.release.signal()
        try expectEqual(probeDone.wait(timeout: .now() + 3), .success)

        let finalState = watcher.getState()
        try expect(!finalState.isInstalled(.codex))
        try expect(!finalState.isInstalled(.paseo))
        try expect(finalState.isInstalled(.claudeCode))
        try expectEqual(ctrl.observed.last, finalState)

        // Re-entrant onChange calling markNotInstalled does not deadlock and delivers monotonic snapshots.
        final class ReentrantBox: @unchecked Sendable {
            let lock = NSLock()
            var watcher: PresenceWatcher?
            var triggered = false
            var observed: [PresenceState] = []
        }
        let reBox = ReentrantBox()
        let reWatcher = PresenceWatcher(
            probeBundleInstalled: { _ in true },
            onChange: { state in
                reBox.lock.lock()
                reBox.observed.append(state)
                let shouldTrigger = !reBox.triggered && !state.isInstalled(.codex)
                if shouldTrigger { reBox.triggered = true }
                let w = reBox.watcher
                reBox.lock.unlock()
                if shouldTrigger {
                    w?.markNotInstalled(.paseo)
                }
            }
        )
        reBox.watcher = reWatcher
        reWatcher.start()
        reWatcher.markNotInstalled(.codex)
        try expect(!reWatcher.getState().isInstalled(.codex))
        try expect(!reWatcher.getState().isInstalled(.paseo))
        try expectEqual(reBox.observed.last, reWatcher.getState())

        // Stale probe cannot overwrite a newer probe or commit after stop -> start.
        final class ProbeRace: @unchecked Sendable {
            let lock = NSLock()
            var blockFirst = false
            var claudeInstalled = true
            let firstEntered = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
        }
        let race = ProbeRace()
        let seqWatcher = PresenceWatcher(
            probeBundleInstalled: { bundleID in
                if bundleID == SwitchTarget.claudeCode.bundleID {
                    race.lock.lock()
                    let shouldBlock = race.blockFirst
                    race.blockFirst = false
                    let installed = race.claudeInstalled
                    race.lock.unlock()
                    if shouldBlock {
                        race.firstEntered.signal()
                        _ = race.releaseFirst.wait(timeout: .now() + 3)
                        return true // stale result saying claude is still installed
                    }
                    return installed
                }
                return true
            },
            onChange: { _ in }
        )
        seqWatcher.start() // initial probe runs & blocks? No, wait: set blockFirst = false for start!
        // Reset cleanly: first call happened in start(), test overlapping probes now.
        race.lock.lock()
        race.blockFirst = true
        race.claudeInstalled = false
        race.lock.unlock()

        let staleDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            seqWatcher.probeNow()
            staleDone.signal()
        }
        try expectEqual(race.firstEntered.wait(timeout: .now() + 3), .success)

        // Newer probe runs and commits claudeCode = false.
        seqWatcher.probeNow()
        try expect(!seqWatcher.getState().isInstalled(.claudeCode))

        // Release stale probe returning claudeCode = true -> must be ignored.
        race.releaseFirst.signal()
        try expectEqual(staleDone.wait(timeout: .now() + 3), .success)
        try expect(!seqWatcher.getState().isInstalled(.claudeCode))

        // Pre-stop probe returning stale state after stop -> start must also be ignored.
        race.lock.lock()
        race.blockFirst = true
        race.claudeInstalled = false
        race.lock.unlock()
        let preStopDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            seqWatcher.probeNow()
            preStopDone.signal()
        }
        try expectEqual(race.firstEntered.wait(timeout: .now() + 3), .success)
        seqWatcher.stop()
        seqWatcher.start()
        race.releaseFirst.signal()
        try expectEqual(preStopDone.wait(timeout: .now() + 3), .success)
        try expect(!seqWatcher.getState().isInstalled(.claudeCode))
    }
}

enum LightHookCLITests {
    static let allTests: [(String, () throws -> Void)] = [
        ("LightHook.claudeAndAntigravityEndToEnd", claudeAndAntigravityEndToEnd),
        ("LightHook.antigravityRepliesWhenPeerDisconnects", antigravityRepliesWhenPeerDisconnects),
        ("LightHook.ignoresCodexBackgroundTurns", ignoresCodexBackgroundTurns),
    ]

    static func ignoresCodexBackgroundTurns() throws {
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
            try send("UserPromptSubmit", sessionId: id, fields: ["prompt": prompt, "transcript_path": NSNull()])
            try expect(store.getState().sessions.isEmpty, "Background prompt appeared in the session list")
            try send("PreToolUse", sessionId: id, fields: ["tool_name": "Bash"])
            try send(endEvent, sessionId: id)
            try expect(store.getState().sessions.isEmpty, "A follow-up event created an orphan session")
        }

        let persisted = UUID().uuidString.lowercased()
        try send("UserPromptSubmit", sessionId: persisted, fields: ["prompt": branchName, "transcript_path": "/tmp/rollout.jsonl"])
        let normal = UUID().uuidString.lowercased()
        try send("UserPromptSubmit", sessionId: normal, fields: ["prompt": "Generate a short git branch name for this change."])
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
