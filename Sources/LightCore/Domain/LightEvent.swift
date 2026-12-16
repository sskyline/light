import Foundation

extension EventType {
    public var displayLabel: String {
        switch self {
        case .sessionStart: return "会话开始"
        case .sessionEnd: return "会话结束"
        case .userPrompt: return "开始处理"
        case .toolUse: return "调用工具"
        case .approvalRequest: return "审批请求"
        case .autoApprovalFailed: return "自动审批失败"
        case .toolResult: return "工具返回"
        case .stop: return "本轮结束"
        case .interrupt: return "已中断"
        case .notification: return "通知"
        case .error: return "出错"
        case .subagentStart: return "子代理启动"
        case .subagentStop: return "子代理结束"
        }
    }

    public var isMilestone: Bool {
        switch self {
        case .userPrompt, .stop, .interrupt, .error, .autoApprovalFailed:
            return true
        default:
            return false
        }
    }

    public var isToolEvent: Bool {
        self == .toolUse || self == .toolResult || self == .approvalRequest
    }
}

public struct TurnEnd: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case stop
        case interrupt
        case error
    }

    public var type: Kind
    public var timestamp: String

    public init(type: Kind, timestamp: String) {
        self.type = type
        self.timestamp = timestamp
    }
}

public struct LightEvent: Codable, Equatable, Hashable, Sendable {
    public var agent: AgentId
    public var type: EventType
    public var sessionId: String?
    public var tool: String?
    public var toolTarget: String?
    public var toolCallId: String?
    public var approvalId: Int?
    public var message: String?
    public var timestamp: String

    public init(
        agent: AgentId,
        type: EventType,
        sessionId: String? = nil,
        tool: String? = nil,
        toolTarget: String? = nil,
        toolCallId: String? = nil,
        approvalId: Int? = nil,
        message: String? = nil,
        timestamp: String = ISO8601Date.nowString()
    ) {
        self.agent = agent
        self.type = type
        self.sessionId = sessionId
        self.tool = tool
        self.toolTarget = toolTarget
        self.toolCallId = toolCallId
        self.approvalId = approvalId
        self.message = message
        self.timestamp = timestamp
    }
}
