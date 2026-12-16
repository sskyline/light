import Foundation
@testable import LightCore

/// Optional local measurements with synthetic inputs. The functional tests verify invariants
/// separately so slower machines never fail a build just because they missed a timing threshold.
enum SessionBenchmarks {
    static func run() throws {
        let store = StateStore()
        let keys = (0..<40).map { "chat-\($0)" }
        for key in keys {
            store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: key))
        }
        let burst = measure {
            for i in 0..<100_000 {
                store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: keys[i % keys.count],
                                              tool: "Bash", message: "test"))
            }
        }
        let states = store.getState().sessions
        try expectEqual(states.count, keys.count)
        try expect(states.allSatisfy { $0.recent.count == StateStore.recentCap })
        print("100,000 tool events across 40 sessions, no UI    \(ms(burst))")

        let rows = (0..<500).map { i -> SessionState in
            let date = ISO8601Date.string(from: Date(timeIntervalSince1970: Double(1_797_400_595 + i)))
            return SessionState(key: "codex::\(i)", agent: .codex, sessionId: String(i),
                                status: i < 15 ? .working : .idle, pinned: true, lastEventAt: date,
                                startedAt: date, turnEnd: i < 15 ? nil : TurnEnd(type: .stop, timestamp: date))
        }
        let snapshot = AppStateSnapshot(sessions: rows)
        let lists = (0..<30).map { _ in
            measure { precondition(SessionList(snapshot).groups.count == rows.count) }
        }
        print("500-row session projection, median of 30 runs    \(ms(median(lists)))")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("light-benchmark-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let lines = (0..<5000).map { _ in
            #"{"id":"\#(UUID().uuidString.lowercased())","thread_name":"Test"}"#
        }
        try Data(lines.joined(separator: "\n").utf8).write(to: home.appendingPathComponent("session_index.jsonl"))
        let misses = (0..<20).map { _ in UUID().uuidString.lowercased() }
        var cold: [Double] = [], cached: [Double] = []
        for _ in 0..<5 {
            var index = CodexTitleIndex()
            func lookup() {
                let titles = index.read(home: home.path)
                precondition(titles.count == 5000 && misses.allSatisfy { titles[$0] == nil })
            }
            cold.append(measure(lookup))
            cached.append(measure(lookup))
            try expectEqual(index.scans, 1)
        }
        print("20 misses in 5,000 titles, median of 5 runs      \(ms(median(cold))) cold, \(ms(median(cached))) cached")
    }

    private static func measure(_ work: () -> Void) -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        work()
        return (ProcessInfo.processInfo.systemUptime - start) * 1000
    }

    private static func median(_ times: [Double]) -> Double {
        let ordered = times.sorted()
        return (ordered[(ordered.count - 1) / 2] + ordered[ordered.count / 2]) / 2
    }

    private static func ms(_ value: Double) -> String { String(format: "%.3f ms", value) }
}
