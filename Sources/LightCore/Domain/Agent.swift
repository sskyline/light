import Foundation

extension AgentId {
    public static let displayOrder: [AgentId] = [.claudeCode, .codex, .antigravity, .trae]

    public var shortName: String {
        switch self {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .trae: return "Trae"
        }
    }

    public var fullName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .trae: return "Trae"
        }
    }

    public var hasSessionTitles: Bool {
        self == .claudeCode || self == .codex || self == .antigravity
    }

    public var isResumable: Bool {
        self == .claudeCode || self == .codex
    }
}

public enum AgentStatus: String, Codable, Hashable, Sendable {
    case idle
    case working
    case waiting
    case autoApprovalFailed = "auto_approval_failed"
    case done
    case error

    public var priority: Int {
        switch self {
        case .error: return -1
        case .autoApprovalFailed: return 0
        case .waiting, .working: return 1
        case .done: return 2
        case .idle: return 3
        }
    }
}
