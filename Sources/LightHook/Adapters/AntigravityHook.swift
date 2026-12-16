import Foundation
import LightEvents

enum AntigravityHook {
    private static let antigravityAutoBlocks: [String] = [
        "Action blocked by Mango safety policy",
        "Action blocked by Remy safety policy",
        "the auto-run safety check could not run",
        "the auto-run safety check did not complete",
        "the auto-run safety check is misconfigured",
        "the auto-run safety check did not reach a decision",
        "the auto-run safety check has no filesystem to inspect"
    ]

    private static func sliceText(_ value: Any?, max: Int = 400) -> String? {
        HookInput.summary(value as? String, limit: max, suffix: "")
    }

    private static func antigravityErrorMessage(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let text = value as? String else { return "unknown error" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isAntigravityAutoReviewError(_ error: Any?) -> Bool {
        guard let str = error as? String else { return false }
        let verdict = str.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^Encountered error in tool execution:\\s*", with: "", options: [.regularExpression, .caseInsensitive])
        return antigravityAutoBlocks.contains { label in
            verdict == label || verdict == label + "." || verdict.hasPrefix(label + ": ")
        }
    }

    private static func antigravityToolTarget(tool: String?, args: [String: Any]?) -> String? {
        guard let tool, let args else { return nil }
        switch tool {
        case "run_command":
            guard let rawCmd = args["CommandLine"] as? String else { return nil }
            let cmd = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = cmd.range(of: "^(?:npm|pnpm|yarn)\\s+(?:run\\s+[\\w:.-]+|test|build|install|lint)\\b", options: .regularExpression) {
                return String(cmd[r].replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).prefix(100))
            }
            if let r = cmd.range(of: "^git\\s+[a-z][a-z-]*\\b", options: .regularExpression) {
                return String(cmd[r].replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).prefix(100))
            }
            let regex = try? NSRegularExpression(pattern: "^(?:[\\w./-]*/)?([\\w.-]+)(?=\\s|$)")
            let nsRange = NSRange(cmd.startIndex..<cmd.endIndex, in: cmd)
            if let match = regex?.firstMatch(in: cmd, range: nsRange),
               let r = Range(match.range(at: 1), in: cmd) {
                return String(cmd[r].prefix(100))
            }
            return nil
        case "view_file", "replace_file_content", "multi_replace_file_content", "write_to_file":
            let fileKey = (tool == "view_file") ? "AbsolutePath" : "TargetFile"
            guard let file = args[fileKey] as? String,
                  !file.contains("\r"), !file.contains("\n"), !file.contains("\0") else {
                return nil
            }
            let leaf = file.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .last.map(String.init)
            guard let leaf, !leaf.isEmpty else { return nil }
            return String(leaf.prefix(160))
        default:
            return nil
        }
    }

    static func event(name: String, input: HookInput.Fields) -> RawIncomingEvent? {
        guard let id = input["conversationId"] as? String,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let error = antigravityErrorMessage(input["error"])
        let denied = isAntigravityAutoReviewError(error)
        switch name {
        case "PreInvocation":
            let num = input["invocationNum"] as? Int ?? 0
            return RawIncomingEvent(agent: .antigravity, type: num == 0 ? .userPrompt : .toolResult, sessionId: id)
        case "PostToolUse":
            let call = input["toolCall"] as? HookInput.Fields
            let tool = sliceText(call?["name"], max: 80)
            if denied {
                return RawIncomingEvent(agent: .antigravity, type: .autoApprovalFailed, sessionId: id,
                                        tool: tool, message: sliceText(error))
            }
            let target = antigravityToolTarget(tool: tool, args: call?["args"] as? HookInput.Fields)
            let text = error.map { "工具失败：\($0)" } ?? "\(tool ?? "tool") completed"
            return RawIncomingEvent(agent: .antigravity, type: .toolResult, sessionId: id, tool: tool,
                                    toolTarget: target, message: sliceText(text))
        case "Stop":
            let reason = sliceText(input["terminationReason"])
            if error != nil || reason?.uppercased() == "ERROR" {
                return RawIncomingEvent(agent: .antigravity, type: .error, sessionId: id,
                                        message: sliceText(error) ?? reason, autoApprovalFailed: denied)
            }
            if (input["fullyIdle"] as? Bool) == false {
                return RawIncomingEvent(agent: .antigravity, type: .toolResult, sessionId: id, message: "后台任务仍在运行")
            }
            return RawIncomingEvent(agent: .antigravity, type: .stop, sessionId: id, message: reason)
        default:
            return nil
        }
    }
}
