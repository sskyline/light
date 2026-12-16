import Foundation
import SQLite3

public struct TitleRetry: Sendable {
    public let after: Date
    private let delay: TimeInterval

    public init(previous: TitleRetry?, now: Date) {
        delay = min((previous?.delay ?? 2.5) * 2, 60)
        after = now.addingTimeInterval(delay)
    }
}

public enum SessionTitles {
    public static func readCodexThreadTitle(
        threadId: String,
        codexHome: String = AgentConfigPaths.resolve().codexDir
    ) -> String? {
        let indexPath = (codexHome as NSString).appendingPathComponent("session_index.jsonl")
        guard let content = try? String(contentsOfFile: indexPath, encoding: .utf8) else { return nil }
        for line in content.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String,
                  id == threadId else {
                continue
            }
            if let name = obj["thread_name"] as? String {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        return nil
    }

    public static func readClaudeSessionTitle(
        sessionId: String,
        claudeHome: String = AgentConfigPaths.resolve().claudeDir
    ) -> String? {
        guard Validation.isSessionUUID(sessionId) else { return nil }
        let projectsDir = (claudeHome as NSString).appendingPathComponent("projects")
        guard let transcript = findClaudeTranscript(projectsDir: projectsDir, sessionId: sessionId),
              let file = fopen(transcript, "r") else { return nil }
        defer { fclose(file) }

        var customTitle = ""
        var autoTitle = ""
        var line: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(line) }
        while true {
            let length = getline(&line, &capacity, file)
            guard length > 0, let bytes = line else { break }
            guard strstr(bytes, "\"custom-title\"") != nil || strstr(bytes, "\"ai-title\"") != nil else { continue }
            let data = Data(bytes: bytes, count: length)
            guard let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sid = entry["sessionId"] as? String,
                  sid == sessionId else {
                continue
            }
            let type = entry["type"] as? String
            if type == "custom-title", let title = entry["customTitle"] as? String {
                customTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if type == "ai-title", let title = entry["aiTitle"] as? String {
                autoTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if !customTitle.isEmpty { return customTitle }
        if !autoTitle.isEmpty { return autoTitle }
        return nil
    }

    private static func findClaudeTranscript(projectsDir: String, sessionId: String) -> String? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: projectsDir) else { return nil }
        var latestPath: String?
        var latestDate = Date.distantPast
        for name in entries {
            let dirPath = (projectsDir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dirPath, isDirectory: &isDir), isDir.boolValue else { continue }
            let candidate = (dirPath as NSString).appendingPathComponent("\(sessionId).jsonl")
            guard let attrs = try? fm.attributesOfItem(atPath: candidate),
                  let type = attrs[.type] as? FileAttributeType,
                  type == .typeRegular else {
                continue
            }
            let mtime = (attrs[.modificationDate] as? Date) ?? Date.distantPast
            if latestPath == nil || mtime > latestDate {
                latestPath = candidate
                latestDate = mtime
            }
        }
        return latestPath
    }

    private static let antigravityTitleRegex = try! NSRegularExpression(
        pattern: "^title:[ \\t]*(\"(?:[^\"\\\\\\r\\n]|\\\\.)*\")",
        options: [.anchorsMatchLines]
    )

    public static func readAntigravitySessionTitle(
        sessionId: String,
        geminiHome: String = (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".gemini")
    ) -> String? {
        guard Validation.isSessionUUID(sessionId) else { return nil }
        for dir in ["antigravity", "antigravity-ide", "antigravity-cli"] {
            let file = (((geminiHome as NSString).appendingPathComponent(dir) as NSString)
                .appendingPathComponent("annotations") as NSString)
                .appendingPathComponent("\(sessionId).pbtxt")
            guard let annotation = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            let range = NSRange(annotation.startIndex..<annotation.endIndex, in: annotation)
            guard let match = antigravityTitleRegex.firstMatch(in: annotation, range: range),
                  let quotedRange = Range(match.range(at: 1), in: annotation) else {
                continue
            }
            let quoted = String(annotation[quotedRange])
            if let data = quoted.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(String.self, from: data) {
                let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}

/// Local metadata used by the panel. A missing database row can appear after a hook event.
public struct AntigravityConversationInfo: Sendable {
    public var title: String?
    public var parentID: String?
    public var isQuote = false
    public var relationshipKnown = false

    public static func read(sessionID: String, geminiHome: String) -> Self {
        var info = Self(title: SessionTitles.readAntigravitySessionTitle(sessionId: sessionID, geminiHome: geminiHome))
        guard Validation.isSessionUUID(sessionID) else { return info }
        for directory in ["antigravity", "antigravity-ide", "antigravity-cli"] {
            let path = URL(fileURLWithPath: geminiHome).appendingPathComponent(directory)
                .appendingPathComponent("conversation_summaries.db").path
            var handle: OpaquePointer?
            let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
            defer { sqlite3_close(handle) }
            guard result == SQLITE_OK, let handle else { continue }

            func firstText(_ query: String) -> String? {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
                return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let parent = firstText("SELECT parent_id FROM conversation_parents WHERE conversation_id = ?")
                ?? firstText("SELECT COALESCE(parent_conversation_id, '') FROM conversation_summaries WHERE conversation_id = ?")
            guard let parent else { continue }
            info.relationshipKnown = true
            if Validation.isSessionUUID(parent), parent.caseInsensitiveCompare(sessionID) != .orderedSame {
                info.parentID = parent
                // The first indexed user message identifies a quote more clearly than its generated title.
                if var prompt = firstText("""
                    SELECT substr(user_body, 1, 240) FROM conversations_fts
                    WHERE conversation_id = ? AND chunk_index >= 0 AND user_body != ''
                    ORDER BY chunk_index LIMIT 1
                    """) {
                    if prompt.hasPrefix("@[Quote]") {
                        info.isQuote = true
                        prompt = String(prompt.dropFirst("@[Quote]".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let line = prompt.split(whereSeparator: \.isNewline).first {
                        info.title = String(line.prefix(120))
                    }
                }
                if info.title == nil {
                    info.title = firstText("SELECT title FROM conversations_fts WHERE conversation_id = ? AND chunk_index = -1 LIMIT 1")
                }
            }
            if info.title?.isEmpty != false {
                info.title = firstText("SELECT title FROM conversation_summaries WHERE conversation_id = ?")
                if info.title?.isEmpty == true { info.title = nil }
            }
            break
        }
        return info
    }
}

/// Local hierarchy metadata for Codex threads read from `state_5.sqlite`.
public struct CodexThreadInfo: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case root
        case subagent(rootParentId: String, name: String?)
        case internalOther
    }

    public var title: String?
    public var kind: Kind
    public var relationshipKnown: Bool

    public init(title: String? = nil, kind: Kind = .root, relationshipKnown: Bool = false) {
        self.title = title
        self.kind = kind
        self.relationshipKnown = relationshipKnown
    }

    public static func read(
        threadId: String,
        codexHome: String = AgentConfigPaths.resolve().codexDir
    ) -> Self {
        let indexTitle = SessionTitles.readCodexThreadTitle(threadId: threadId, codexHome: codexHome)
        guard Validation.isSessionUUID(threadId) else {
            return Self(title: indexTitle, kind: .root, relationshipKnown: false)
        }
        let dbPath = (codexHome as NSString).appendingPathComponent("state_5.sqlite")
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return Self(title: indexTitle, kind: .root, relationshipKnown: false)
        }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return Self(title: indexTitle, kind: .root, relationshipKnown: false)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        var columns = Set<String>()
        do {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA table_info(threads)", -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let namePtr = sqlite3_column_text(stmt, 1) {
                        columns.insert(String(cString: namePtr))
                    }
                }
            }
        }
        guard columns.contains("id") else {
            return Self(title: indexTitle, kind: .root, relationshipKnown: false)
        }

        let wanted = ["source", "attached_thread_parent_id", "agent_nickname", "agent_role", "agent_path", "title"]
        let selectList = wanted.map { columns.contains($0) ? $0 : "NULL AS \($0)" }.joined(separator: ", ")
        let sql = "SELECT \(selectList) FROM threads WHERE id = ?1 OR lower(id) = ?2 LIMIT 1"

        struct ThreadRow {
            var source: String?
            var attachedParentId: String?
            var nickname: String?
            var role: String?
            var path: String?
            var title: String?
        }

        func readRow(_ id: String) -> ThreadRow? {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            let lower = id.lowercased()
            sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, lower, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            func col(_ idx: Int32) -> String? {
                guard let ptr = sqlite3_column_text(stmt, idx) else { return nil }
                let s = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                return s.isEmpty ? nil : s
            }
            return ThreadRow(
                source: col(0),
                attachedParentId: col(1),
                nickname: col(2),
                role: col(3),
                path: col(4),
                title: col(5)
            )
        }

        func parseParentAndMeta(_ row: ThreadRow) -> (parentId: String?, isInternalOther: Bool, name: String?) {
            var parentId: String?
            var isInternalOther = false
            var nickname = row.nickname
            var role = row.role
            var path = row.path

            if let source = row.source,
               let data = source.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let subagent = obj["subagent"] as? [String: Any] {
                    if let spawn = subagent["thread_spawn"] as? [String: Any] {
                        if let pid = (spawn["parent_thread_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !pid.isEmpty {
                            parentId = pid
                        }
                        if nickname == nil, let n = spawn["agent_nickname"] as? String { nickname = n }
                        if role == nil, let r = spawn["agent_role"] as? String { role = r }
                        if path == nil, let p = spawn["agent_path"] as? String { path = p }
                    } else if subagent["other"] != nil {
                        isInternalOther = true
                    }
                } else if obj["subagent"] is String {
                    // Externally-tagged unit variants such as {"subagent": "review"} or {"subagent": "compact"}.
                    isInternalOther = true
                }
            }
            if parentId == nil {
                parentId = row.attachedParentId
            }
            if let pid = parentId?.trimmingCharacters(in: .whitespacesAndNewlines), Validation.isSessionUUID(pid) {
                parentId = pid.lowercased()
            } else {
                parentId = nil
            }
            let leaf = path?
                .split(separator: "/")
                .last
                .map(String.init)
            let name = Validation.sanitizeSubagentName(nickname)
                ?? Validation.sanitizeSubagentName(role)
                ?? Validation.sanitizeSubagentName(leaf)
            return (parentId, isInternalOther, name)
        }

        let normalizedId = threadId.lowercased()
        guard let row = readRow(threadId) else {
            return Self(title: indexTitle, kind: .root, relationshipKnown: false)
        }

        let parsed = parseParentAndMeta(row)
        if let firstParent = parsed.parentId, firstParent != normalizedId {
            var root = firstParent
            var visited: Set<String> = [normalizedId, firstParent]
            for _ in 0..<8 {
                guard let parentRow = readRow(root),
                      let nextParent = parseParentAndMeta(parentRow).parentId,
                      visited.insert(nextParent).inserted else {
                    break
                }
                root = nextParent
            }
            return Self(
                title: indexTitle ?? row.title,
                kind: .subagent(rootParentId: root, name: parsed.name),
                relationshipKnown: true
            )
        }

        if parsed.isInternalOther {
            return Self(title: indexTitle ?? row.title, kind: .internalOther, relationshipKnown: true)
        }

        return Self(title: indexTitle ?? row.title, kind: .root, relationshipKnown: true)
    }
}

public final class ClaudeDesktopLookup: @unchecked Sendable {
    private let appSupport: String
    private let lock = NSLock()
    private var cachedIndex: [String: String?]?
    private var expiresAt: Date = .distantPast

    public init(appSupport: String = (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent("Library/Application Support")) {
        self.appSupport = appSupport
    }

    public func findLocalSessionId(cliId: String, refresh: Bool = false) -> String? {
        guard Validation.isSessionUUID(cliId) else { return nil }
        let now = Date()
        lock.lock()
        let needRebuild = refresh || cachedIndex == nil || now >= expiresAt
        lock.unlock()

        let index: [String: String?]
        if needRebuild {
            let built = buildIndex()
            lock.lock()
            cachedIndex = built
            expiresAt = Date().addingTimeInterval(5)
            lock.unlock()
            index = built
        } else {
            lock.lock()
            index = cachedIndex ?? [:]
            lock.unlock()
        }
        return index[cliId.lowercased()] ?? nil
    }

    private func buildIndex() -> [String: String?] {
        let fm = FileManager.default
        var index: [String: String?] = [:]
        for profile in ["Claude", "Claude-3p"] {
            let root = ((appSupport as NSString).appendingPathComponent(profile) as NSString)
                .appendingPathComponent("claude-code-sessions")
            guard let accounts = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for account in accounts {
                let accountDir = (root as NSString).appendingPathComponent(account)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: accountDir, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let orgs = try? fm.contentsOfDirectory(atPath: accountDir) else { continue }
                for org in orgs {
                    let orgDir = (accountDir as NSString).appendingPathComponent(org)
                    var orgIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: orgDir, isDirectory: &orgIsDir), orgIsDir.boolValue else { continue }
                    guard let files = try? fm.contentsOfDirectory(atPath: orgDir) else { continue }
                    for file in files where file.hasSuffix(".json") {
                        let id = String(file.dropLast(5))
                        guard Validation.isClaudeDesktopId(id) else { continue }
                        let filePath = (orgDir as NSString).appendingPathComponent(file)
                        guard let data = fm.contents(atPath: filePath),
                              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              (record["sessionId"] as? String) == id,
                              (record["isArchived"] as? Bool) != true else {
                            continue
                        }
                        var cliIds: [String] = []
                        if let primary = record["cliSessionId"] as? String {
                            cliIds.append(primary)
                        }
                        if let previous = record["previousCliSessionIds"] as? [String] {
                            cliIds.append(contentsOf: previous)
                        }
                        for cliId in cliIds where Validation.isSessionUUID(cliId) {
                            let key = cliId.lowercased()
                            if let existing = index[key] {
                                if existing != id {
                                    index[key] = .some(nil)
                                }
                            } else {
                                index[key] = .some(id)
                            }
                        }
                    }
                }
            }
        }
        return index
    }
}

public enum DesktopDestinationLookup {
    public static func lookup(
        agent: AgentId,
        id: String,
        refresh: Bool,
        codexDatabase: String = (AgentConfigPaths.resolve().codexDir as NSString).appendingPathComponent("state_5.sqlite"),
        claudeLookup: ClaudeDesktopLookup = ClaudeDesktopLookup()
    ) -> JumpTarget? {
        guard Validation.isSessionUUID(id) else { return nil }
        if agent == .claudeCode {
            if let localId = claudeLookup.findLocalSessionId(cliId: id, refresh: refresh) {
                return .claudeDesktop(id: localId)
            }
            return nil
        }
        if agent == .codex {
            if readCodexOriginator(databasePath: codexDatabase, threadId: id.lowercased()) == "Codex Desktop" {
                return .codex(id: id)
            }
        }
        return nil
    }

    public static func readCodexOriginator(databasePath: String, threadId: String) -> String? {
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let sql = "SELECT originator FROM threads WHERE id = ?1 LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            return String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}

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
