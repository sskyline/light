import Foundation
import LightEvents

enum ClaudeHook {
    static func eventType(_ name: String) -> EventType? {
        switch name {
        case "PermissionDenied": return .autoApprovalFailed
        case "PermissionRequest", "permission_request": return .approvalRequest
        case "PostToolUse", "post_tool_use": return .toolResult
        case "SubagentStart": return .subagentStart
        case "SubagentStop": return .subagentStop
        case "interrupt": return nil
        default: return EventType(rawValue: name)
        }
    }

    static func event(type: EventType, input: HookInput.Fields) -> RawIncomingEvent {
        func first(_ keys: [String]) -> String? {
            for key in keys {
                if let value = input[key] as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        let tool = input["tool_name"] as? String
        var message: String?
        var internalPrompt = false
        if type == .autoApprovalFailed {
            message = input["reason"] as? String
        } else {
            if type == .toolUse || type == .approvalRequest || type == .toolResult {
                let args = input["tool_input"] as? HookInput.Fields
                let detail = args?["command"] as? String ?? args?["description"] as? String ?? args?["file_path"] as? String
                if let detail {
                    let text = tool.map { "\($0): \(detail)" } ?? detail
                    message = type == .toolResult ? "completed: " + text : text
                } else if type == .toolResult, let tool {
                    message = "\(tool) completed"
                }
            }
            if message == nil, let prompt = input["prompt"] as? String {
                let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                internalPrompt = type == .userPrompt && (trimmed.hasPrefix("<agent-message") || trimmed.hasPrefix("<task-notification"))
                if !internalPrompt { message = prompt }
            } else if message == nil {
                message = input["message"] as? String
            }
        }
        return RawIncomingEvent(
            agent: .claudeCode, type: type, sessionId: first(["session_id"]),
            subagentId: first(["agent_id", "subagent_id"]),
            subagentName: HookInput.summary(first(["agent_type", "subagent_type", "agent_name"]), limit: 60),
            cwd: HookInput.workspace(input), tool: HookInput.summary(tool, limit: 80),
            toolCallId: input["tool_use_id"] as? String,
            message: HookInput.summary(message, limit: 400), isInternalPrompt: internalPrompt
        )
    }
}
