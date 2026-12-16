import Foundation
import LightEvents

enum CodexHook {
    static let ignored: Set<String> = ["SessionStart", "session_start", "Enter", "enter"]
    static let types: [String: EventType] = [
        "SessionEnd": .sessionEnd, "session_end": .sessionEnd,
        "Exit": .sessionEnd, "exit": .sessionEnd,
        "UserPromptSubmit": .userPrompt, "user_prompt": .userPrompt,
        "PreToolUse": .toolUse, "tool_use": .toolUse,
        "PostToolUse": .toolResult, "tool_result": .toolResult,
        "PermissionRequest": .approvalRequest, "approval_request": .approvalRequest,
        "PreCompact": .notification, "PostCompact": .notification,
        "SubagentStart": .subagentStart, "subagent_start": .subagentStart,
        "SubagentStop": .subagentStop, "subagent_stop": .subagentStop,
        "Stop": .stop, "stop": .stop,
        "Interrupt": .interrupt, "interrupt": .interrupt,
        "error": .error, "notification": .notification
    ]

    static func event(type: EventType, name: String, input parsed: HookInput.Fields) -> RawIncomingEvent? {
        let env = ProcessInfo.processInfo.environment
        let payloadSessionId: String? = {
            for key in ["session_id", "sessionId", "thread_id", "threadId", "conversation_id", "conversationId"] {
                if let str = parsed[key] as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }()
        let envSessionId = env["LIGHT_CODEX_SESSION_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionId = payloadSessionId
            ?? (envSessionId?.isEmpty == false ? envSessionId : nil)
            ?? findStringByKey(parsed, keys: ["session_id", "sessionId", "thread_id", "threadId", "conversation_id", "conversationId"])

        let prompt = findStringByKey(parsed, keys: ["prompt", "user_prompt", "userPrompt", "message", "text", "input"])

        if CodexTurnFilter.shouldIgnore(type: type, prompt: prompt,
                                        transcriptPath: parsed["transcript_path"] as? String, sessionId: sessionId) {
            return nil
        }
        let tool = findStringByKey(parsed, keys: ["tool_name", "toolName", "tool", "name", "subagent_type", "subagentType"])
        let command = getNestedString(parsed, path: ["tool_input", "command"])
            ?? getNestedString(parsed, path: ["toolInput", "command"])
            ?? getNestedString(parsed, path: ["input", "command"])
            ?? getNestedString(parsed, path: ["arguments", "command"])
            ?? findStringByKey(parsed, keys: ["command", "cmd"])

        let message: String?
        let toolDetail = command.map { cmd in tool.map { "\($0): \(cmd)" } ?? cmd }
        switch type {
        case .interrupt: message = "用户已取消本轮任务"
        case .approvalRequest: message = toolDetail ?? tool.map { "\($0) approval requested" } ?? "approval requested"
        case .toolUse: message = toolDetail ?? tool
        case .toolResult: message = toolDetail.map { "completed: \($0)" } ?? "\(tool ?? "tool") completed"
        case .notification: message = prompt ?? name
        default: message = prompt
        }

        let metadata = Metadata(parsed)
        let parent = metadata.first(["parent_thread_id", "parentThreadId", "parent_session_id", "parentSessionId", "attached_thread_parent_id"])
        let worker = metadata.first(["agent_id", "agentId", "subagent_id", "subagentId"])
        let label = metadata.first(["agent_nickname", "agentNickname", "agent_role", "agentRole", "subagent_type", "subagentType", "agent_type", "agentType"])
            ?? metadata.first(["agent_path", "agentPath"])?.split(separator: "/").last.map(String.init)
        return RawIncomingEvent(
            agent: .codex, type: type, sessionId: sessionId, parentSessionId: parent, subagentId: worker,
            subagentName: HookInput.summary(label, limit: 60, suffix: "..."),
            turnId: parsed["turn_id"] as? String ?? parsed["turnId"] as? String,
            cwd: HookInput.workspace(parsed), tool: HookInput.summary(tool, limit: 80, suffix: "..."),
            toolCallId: parsed["tool_use_id"] as? String ?? parsed["call_id"] as? String,
            message: HookInput.summary(message, limit: 400, suffix: "...")
        )
    }

    private static func findStringByKey(_ obj: Any?, keys: [String], depth: Int = 0) -> String? {
        guard depth <= 4 else { return nil }
        if let arr = obj as? [Any] {
            for item in arr {
                if let found = findStringByKey(item, keys: keys, depth: depth + 1) { return found }
            }
            return nil
        }
        guard let dict = obj as? [String: Any] else { return nil }
        for key in keys {
            if let str = dict[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return str
            }
        }
        for value in dict.values {
            if let found = findStringByKey(value, keys: keys, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func getNestedString(_ dict: [String: Any], path: [String]) -> String? {
        var cur: Any? = dict
        for key in path {
            guard let d = cur as? [String: Any] else { return nil }
            cur = d[key]
        }
        return cur as? String
    }

    private struct Metadata {
        private var containers: [HookInput.Fields]

        init(_ input: HookInput.Fields) {
            containers = [input]
            var source = input["source"] as? HookInput.Fields
            if let raw = input["source"] as? String {
                source = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? HookInput.Fields
            }
            for candidate in [input["subagent"], source?["subagent"]] {
                guard let child = candidate as? HookInput.Fields else { continue }
                containers.append(child)
                if let spawn = child["thread_spawn"] as? HookInput.Fields { containers.append(spawn) }
            }
        }

        func first(_ keys: [String]) -> String? {
            // A nested nickname is more specific than a top-level role.
            for key in keys {
                for fields in containers {
                    let value = (fields[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let value, !value.isEmpty { return value }
                }
            }
            return nil
        }
    }
}
