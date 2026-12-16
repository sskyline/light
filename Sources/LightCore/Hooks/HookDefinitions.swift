import Foundation

extension HookInstaller {
    struct HookSpec: Sendable {
        let event: String
        let arg: String
        let matcher: String?
        let statusMessage: String?
        let timeout: Int?

        init(event: String, arg: String, matcher: String? = nil, statusMessage: String? = nil, timeout: Int? = nil) {
            self.event = event
            self.arg = arg
            self.matcher = matcher
            self.statusMessage = statusMessage
            self.timeout = timeout
        }
    }

    static let claudeSpecs: [HookSpec] = [
        HookSpec(event: "SessionStart", arg: "session_start"),
        HookSpec(event: "SessionEnd", arg: "session_end"),
        HookSpec(event: "UserPromptSubmit", arg: "user_prompt"),
        HookSpec(event: "PreToolUse", arg: "tool_use", matcher: "*"),
        HookSpec(event: "PermissionRequest", arg: "approval_request", matcher: "*"),
        HookSpec(event: "PermissionDenied", arg: "auto_approval_failed", matcher: "*"),
        HookSpec(event: "PostToolUse", arg: "tool_result", matcher: "*"),
        HookSpec(event: "SubagentStart", arg: "subagent_start"),
        HookSpec(event: "SubagentStop", arg: "subagent_stop"),
        HookSpec(event: "Stop", arg: "stop")
    ]

    static let codexSpecs: [HookSpec] = [
        HookSpec(event: "UserPromptSubmit", arg: "UserPromptSubmit", statusMessage: "Light: Codex working"),
        HookSpec(event: "PreToolUse", arg: "PreToolUse", matcher: "*", statusMessage: "Light: Codex tool started"),
        HookSpec(event: "PermissionRequest", arg: "PermissionRequest", matcher: "*", statusMessage: "Light: Codex approval requested"),
        HookSpec(event: "PostToolUse", arg: "PostToolUse", matcher: "*", statusMessage: "Light: Codex tool finished"),
        HookSpec(event: "Stop", arg: "Stop", statusMessage: "Light: Codex turn finished"),
        HookSpec(event: "Interrupt", arg: "Interrupt", statusMessage: "Light: Codex turn interrupted", timeout: 3)
    ]

    // PreToolUse participates in permission decisions in Antigravity. A status
    // monitor must not register it or return an allow/deny decision.
    static let antigravityEvents = ["PreInvocation", "PostToolUse", "Stop"]
    static let antigravityHookName = "light-antigravity"

    private static let managedNativeShapeRegex = try! NSRegularExpression(
        pattern: "^(?:LIGHT_PORT=[0-9]+ )?'(?:[^']|'\\\\'')*' '(?:claude|codex|antigravity)' '(?:[^']|'\\\\'')*'$"
    )

    public static func quoteArg(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func buildNativeCommand(hookBinaryPath: String, agent: String, arg: String, port: Int = Int(LocalHTTPServer.defaultPort)) -> String {
        let prefix = port == Int(LocalHTTPServer.defaultPort) ? "" : "LIGHT_PORT=\(port) "
        return prefix + [hookBinaryPath, agent, arg].map(quoteArg).joined(separator: " ")
    }

    static func isEquivalentHook(command: String, agent: String) -> Bool {
        // An explicitly wrapped Light command can stay in place. A similarly named executable
        // belongs to the user and does not count as an existing Light installation.
        let argument = " " + quoteArg(agent) + " "
        return command.contains("/light-hook'" + argument) || command.contains("'light-hook'" + argument)
            || command.contains("/light-hook" + argument) || command.hasPrefix("light-hook" + argument)
    }

    static func isManagedCommand(_ old: String, agent: String, arg: String) -> Bool {
        let range = NSRange(old.startIndex..<old.endIndex, in: old)
        let suffix = "light-hook' \(quoteArg(agent)) \(quoteArg(arg))"
        guard old.hasSuffix("/" + suffix) || old == "'" + suffix else { return false }
        return managedNativeShapeRegex.firstMatch(in: old, range: range)?.range == range
    }
}
