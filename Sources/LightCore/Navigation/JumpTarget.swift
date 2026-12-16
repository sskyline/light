import Foundation

public enum JumpTargetKind: String, Codable, Hashable, Sendable {
    case codex
    case claudeDesktop = "claude-desktop"
    case antigravityApp = "antigravity-app"
    case iterm
    case ghostty
    case rex

    public var desktopApp: SwitchTarget? {
        switch self {
        case .codex: return .codex
        case .claudeDesktop: return .claudeCode
        case .antigravityApp: return .antigravity
        case .iterm, .ghostty, .rex: return nil
        }
    }

    public func label(idle: Bool) -> String {
        switch self {
        case .codex: return "在 Codex 中打开对话"
        case .claudeDesktop: return "在 Claude 桌面版中打开对话"
        case .antigravityApp: return "打开 Antigravity"
        case .iterm: return idle ? "定位或恢复 iTerm2 分屏" : "定位 iTerm2 分屏"
        case .ghostty: return idle ? "定位或恢复 Ghostty 分屏" : "定位 Ghostty 分屏"
        case .rex: return idle ? "定位或恢复 Rex 分屏" : "定位 Rex 分屏"
        }
    }
}

public enum JumpTarget: Codable, Equatable, Hashable, Sendable {
    case codex(id: String)
    case claudeDesktop(id: String)
    case antigravityApp
    case iterm(id: String)
    case ghostty(id: String)
    case rex(session: String?, id: String)

    public var kind: JumpTargetKind {
        switch self {
        case .codex: return .codex
        case .claudeDesktop: return .claudeDesktop
        case .antigravityApp: return .antigravityApp
        case .iterm: return .iterm
        case .ghostty: return .ghostty
        case .rex: return .rex
        }
    }

    public var id: String {
        switch self {
        case .antigravityApp: return SwitchTarget.antigravity.bundleID
        case .codex(let id), .claudeDesktop(let id), .iterm(let id), .ghostty(let id), .rex(_, let id):
            return id
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, id, session
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(JumpTargetKind.self, forKey: .kind)
        let id = try container.decode(String.self, forKey: .id)
        switch kind {
        case .codex: self = .codex(id: id)
        case .claudeDesktop: self = .claudeDesktop(id: id)
        case .antigravityApp: self = .antigravityApp
        case .iterm: self = .iterm(id: id)
        case .ghostty: self = .ghostty(id: id)
        case .rex:
            let session = try container.decodeIfPresent(String.self, forKey: .session)
            self = .rex(session: session, id: id)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(id, forKey: .id)
        if case .rex(let session, _) = self {
            try container.encodeIfPresent(session, forKey: .session)
        }
    }
}

public struct TerminalPayload: Codable, Equatable, Hashable, Sendable {
    public var kind: String
    public var id: String
    public var session: String?

    public init(kind: String, id: String, session: String? = nil) {
        self.kind = kind
        self.id = id
        self.session = session
    }
}

public struct ResumeSpec: Equatable, Sendable {
    public var agent: AgentId
    public var sessionId: String
    public var cwd: String?

    public init(agent: AgentId, sessionId: String, cwd: String? = nil) {
        self.agent = agent
        self.sessionId = sessionId
        self.cwd = cwd
    }
}
