import Foundation

public enum Validation {
    public static let sessionUUIDRegex = try! NSRegularExpression(
        pattern: "^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$",
        options: [.caseInsensitive]
    )
    public static let claudeDesktopIdRegex = try! NSRegularExpression(
        pattern: "^local_[a-zA-Z0-9-]{1,64}$"
    )
    public static let itermPaneRegex = try! NSRegularExpression(
        pattern: "^w\\d+t\\d+p\\d+:([\\da-f-]+)$",
        options: [.caseInsensitive]
    )
    public static let rexIdRegex = try! NSRegularExpression(
        pattern: "^(session|block|window|client):[a-f\\d]{8}(?:-[a-f\\d]{4}){3}-[a-f\\d]{12}$",
        options: [.caseInsensitive]
    )

    public static func isSessionUUID(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return sessionUUIDRegex.firstMatch(in: value, range: range)?.range == range
    }

    public static func isClaudeDesktopId(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return claudeDesktopIdRegex.firstMatch(in: value, range: range)?.range == range
    }

    public static func isRexId(_ value: String, kind: String) -> Bool {
        guard value.hasPrefix(kind + ":") else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return rexIdRegex.firstMatch(in: value, range: range)?.range == range
    }

    public static func extractItermGUID(_ value: String) -> String? {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = itermPaneRegex.firstMatch(in: value, range: range), match.range == range,
              let guidRange = Range(match.range(at: 1), in: value) else { return nil }
        let guid = String(value[guidRange])
        return isSessionUUID(guid) ? guid : nil
    }

    public static func sanitizeCwd(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.contains("\0") || raw.contains("\r") || raw.contains("\n") { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1024, trimmed.hasPrefix("/") else { return nil }
        return trimmed
    }

    public static func truncate(_ value: String?, max: Int = 200) -> String? {
        guard let value else { return nil }
        if value.count <= max { return value }
        return String(value.prefix(max)) + "…"
    }

    public static func sanitizeSubagentId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.contains("\0") || raw.contains("\r") || raw.contains("\n") { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return nil }
        return trimmed
    }

    public static func sanitizeSubagentName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "[\\r\\n\\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return truncate(collapsed, max: 60)
    }

    public static func shortSessionId(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "default" }
        let cleaned = String(raw.filter { ch in
            ("A"..."Z").contains(ch) || ("a"..."z").contains(ch) || ("0"..."9").contains(ch) || ch == "-"
        })
        let cut = String(cleaned.prefix(12))
        return cut.isEmpty ? "default" : cut
    }
}
