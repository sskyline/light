import Foundation

public enum SwitchTarget: String, CaseIterable, Hashable, Sendable {
    case antigravity = "antigravity"
    case codex = "codex"
    case claudeCode = "claude-code"

    public var bundleID: String {
        switch self {
        case .antigravity: return "com.google.antigravity"
        case .codex: return "com.openai.codex"
        case .claudeCode: return "com.anthropic.claudefordesktop"
        }
    }
}

public struct PresenceState: Equatable, Sendable {
    public var installed: [SwitchTarget: Bool]

    public init(installed: [SwitchTarget: Bool] = [
        .antigravity: true,
        .codex: true,
        .claudeCode: true
    ]) {
        self.installed = installed
    }

    public func isInstalled(_ target: SwitchTarget) -> Bool {
        installed[target] ?? true
    }

    public func isInstalled(agent: AgentId) -> Bool {
        switch agent {
        case .antigravity: return isInstalled(.antigravity)
        case .codex: return isInstalled(.codex)
        case .claudeCode: return isInstalled(.claudeCode)
        case .trae: return false
        }
    }
}
