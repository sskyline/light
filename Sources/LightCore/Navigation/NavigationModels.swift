import Foundation

public struct ValidatedResumeCommand: Equatable, Sendable {
    public let argv: [String]
    public let cwd: String?
    public let shellCommand: String

    public init(argv: [String], cwd: String?, shellCommand: String) {
        self.argv = argv
        self.cwd = cwd
        self.shellCommand = shellCommand
    }
}

public struct OpenJumpResult: Equatable, Sendable {
    public let opened: Bool
    public let reopened: Bool
    public let updatedTarget: JumpTarget?

    public init(opened: Bool, reopened: Bool = false, updatedTarget: JumpTarget? = nil) {
        self.opened = opened
        self.reopened = reopened
        self.updatedTarget = updatedTarget
    }
}

public struct OpenSessionResponse: Equatable, Sendable {
    public let opened: Bool
    public let message: String?

    public let canResumeInNewTab: Bool

    public init(opened: Bool, message: String? = nil, canResumeInNewTab: Bool = false) {
        self.canResumeInNewTab = canResumeInNewTab
        self.opened = opened
        self.message = message
    }
}

public struct RexSessionLocationUnknown: LocalizedError, Sendable {
    public var errorDescription: String? { "无法确认这条会话是否仍在 Rex 中运行。" }
}

public struct NavigationError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}
