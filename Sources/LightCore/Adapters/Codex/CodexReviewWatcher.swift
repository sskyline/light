import Foundation
import SQLite3

public struct CodexDenial: Equatable, Sendable {
    public let id: String
    public let thread: String
    public let turn: String
    public let reason: String?

    public init(id: String, thread: String, turn: String, reason: String?) {
        self.id = id
        self.thread = thread
        self.turn = turn
        self.reason = reason
    }
}

public final class CodexReviewWatcher: @unchecked Sendable {
    private struct TrackedTurn {
        var id: String
        var expires: Date
    }

    private let dbPath: String
    private let onReview: @Sendable (CodexDenial) -> Void
    private let queue = DispatchQueue(label: "com.light.codex-reviews")
    private var turns: [String: TrackedTurn] = [:]
    private var reportedOrder: [String] = []
    private var reportedSet: Set<String> = []
    private var revision: String = ""
    private var generation: Int = 0
    private var timer: DispatchSourceTimer?

    public convenience init(
        dbPath: String = (AgentConfigPaths.resolve().codexDir as NSString).appendingPathComponent("state_5.sqlite"),
        onDenied: @escaping @Sendable (String, String?) -> Void
    ) {
        self.init(dbPath: dbPath, onReview: { row in onDenied(row.thread, row.reason) })
    }

    public init(dbPath: String, onReview: @escaping @Sendable (CodexDenial) -> Void) {
        self.dbPath = dbPath
        self.onReview = onReview
    }

    public func track(thread: String?, turn: String?, event: EventType) {
        queue.async { [weak self] in
            self?.trackLocked(thread: thread, turn: turn, event: event)
        }
    }

    private func trackLocked(thread: String?, turn: String?, event: EventType) {
        guard let thread = thread?.lowercased(), Validation.isSessionUUID(thread) else { return }
        guard event != .sessionEnd, let turnId = turn?.lowercased(), Validation.isSessionUUID(turnId) else {
            if event == .sessionEnd || event == .userPrompt {
                turns.removeValue(forKey: thread)
            }
            return
        }
        if let existing = turns[thread], existing.id != turnId {
            if event != .userPrompt { return }
            turns[thread] = TrackedTurn(id: turnId, expires: Date())
            generation += 1
        } else if turns[thread] == nil {
            turns[thread] = TrackedTurn(id: turnId, expires: Date())
            generation += 1
        }
        let ended = (event == .stop || event == .interrupt || event == .error)
        turns[thread]?.expires = Date().addingTimeInterval(ended ? 12 : 300)
        startTimerIfNeeded()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            self?.pollLocked()
        }
        timer = t
        t.resume()
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    // Called by the owner only after the listener has stopped submitting work.
    func stopAndWait() { queue.sync { stopLocked() } }

    private func stopLocked() {
        timer?.cancel()
        timer = nil
        turns.removeAll()
        revision = ""
    }

    private func pollLocked() {
        let now = Date()
        turns = turns.filter { $0.value.expires > now }
        if turns.isEmpty {
            stopLocked()
            return
        }
        let fm = FileManager.default
        guard let dbAttrs = try? fm.attributesOfItem(atPath: dbPath) else { return }
        let dbIno = (dbAttrs[.systemFileNumber] as? NSNumber)?.int64Value ?? 0
        let dbMtime = (dbAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let walAttrs = try? fm.attributesOfItem(atPath: dbPath + "-wal")
        let walMtime = (walAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let walSize = (walAttrs?[.size] as? NSNumber)?.int64Value ?? 0
        let currentRevision = "\(generation)/\(dbIno)/\(dbMtime)/\(walMtime)/\(walSize)"
        if currentRevision == revision { return }

        let snapshot = turns.mapValues(\.id)
        let denials = Self.readCodexDenials(databasePath: dbPath, turns: snapshot)
        for row in denials {
            guard turns[row.thread]?.id == row.turn, !reportedSet.contains(row.id) else { continue }
            reportedSet.insert(row.id)
            reportedOrder.append(row.id)
            if reportedOrder.count > 1024 {
                let oldest = reportedOrder.removeFirst()
                reportedSet.remove(oldest)
            }
            onReview(row)
        }
        revision = currentRevision
    }

    public static func readCodexDenials(databasePath: String, turns: [String: String]) -> [CodexDenial] {
        let validPairs = turns.filter { Validation.isSessionUUID($0.key) && Validation.isSessionUUID($0.value) }
        guard !validPairs.isEmpty, FileManager.default.fileExists(atPath: databasePath) else { return [] }

        var db: OpaquePointer?
        let rc = sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)

        let idsClause = validPairs.map { "('\($0.key)', '\($0.value)')" }.joined(separator: ",")
        let query = """
        WITH tracked(thread, turn) AS (VALUES \(idsClause)),
        reviews AS (
          SELECT id, thread_id AS thread,
            CASE WHEN json_valid(CAST(record AS TEXT)) THEN CAST(record AS TEXT) END AS data
          FROM guardian_review_feedback WHERE thread_id IN (SELECT thread FROM tracked)
        ), denied AS (
          SELECT id, thread,
            json_extract(data, '$.reviewed_turn_id') AS turn,
            json_extract(data, '$.status') AS status,
            json_extract(data, '$.decision') AS decision
          FROM reviews
          WHERE json_extract(data, '$.reviewed_thread_id') = thread
            AND (thread, turn) IN (SELECT thread, turn FROM tracked)
            AND status IN ('denied', 'timedOut', 'timed_out')
        )
        SELECT id, thread, turn,
          CASE WHEN status IN ('timedOut', 'timed_out') THEN '自动审批超时'
               WHEN json_valid(decision) THEN substr(json_extract(decision, '$.rationale'), 1, 400)
          END AS reason
        FROM denied
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var results: [CodexDenial] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let threadPtr = sqlite3_column_text(stmt, 1),
                  let turnPtr = sqlite3_column_text(stmt, 2) else {
                continue
            }
            let id = String(cString: idPtr)
            let thread = String(cString: threadPtr)
            let turn = String(cString: turnPtr)
            let reason = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            if turns[thread] == turn {
                results.append(CodexDenial(id: id, thread: thread, turn: turn, reason: reason))
            }
        }
        return results
    }
}
