import Foundation
import SQLite3

extension SessionTitles {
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

    public static func read(sessionID: String, geminiHome: String, includeTitles: Bool = true) -> Self {
        var info = Self(title: includeTitles ? SessionTitles.readAntigravitySessionTitle(sessionId: sessionID, geminiHome: geminiHome) : nil)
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
                guard includeTitles else { break }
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
            if includeTitles, info.title?.isEmpty != false {
                info.title = firstText("SELECT title FROM conversation_summaries WHERE conversation_id = ?")
                if info.title?.isEmpty == true { info.title = nil }
            }
            break
        }
        return info
    }
}
