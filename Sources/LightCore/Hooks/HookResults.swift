import Foundation

public struct HookTargetResult: Equatable, Sendable {
    public let target: String
    public let path: String
    public var changed: Bool
    public var added: Int
    public var updated: Int
    public var skipped: Int
    public var backupPath: String?
    public var error: String?

    public init(
        target: String,
        path: String,
        changed: Bool = false,
        added: Int = 0,
        updated: Int = 0,
        skipped: Int = 0,
        backupPath: String? = nil,
        error: String? = nil
    ) {
        self.target = target
        self.path = path
        self.changed = changed
        self.added = added
        self.updated = updated
        self.skipped = skipped
        self.backupPath = backupPath
        self.error = error
    }
}

public struct InstallHooksResult: Equatable, Sendable {
    public let claude: HookTargetResult
    public let codex: HookTargetResult
    public let antigravity: HookTargetResult
    public let hookDir: String

    public init(claude: HookTargetResult, codex: HookTargetResult, antigravity: HookTargetResult, hookDir: String) {
        self.claude = claude
        self.codex = codex
        self.antigravity = antigravity
        self.hookDir = hookDir
    }
}

extension HookInstaller {
    public static func formatInstallResult(_ result: InstallHooksResult) -> String {
        let lines = [
            "Hook 配置明细",
            "补齐缺失事件，更新 Light 生成的旧路径。保留自定义命令和其他 Hook。",
            "",
            formatTargetResult(result.claude),
            formatTargetResult(result.codex),
            formatTargetResult(result.antigravity),
            "",
            "Hook 执行目录  \(result.hookDir)",
            "",
            "重启 Claude Code 或 Codex，并在 CLI 中运行 /hooks 信任新增的 Hook。",
            "Antigravity 会在下一轮对话加载配置。若未生效，请完全退出后重新启动。",
            "Antigravity 支持工作、工具完成、完成和出错状态。暂不检测等待审批或窗口关闭。"
        ]
        return lines.joined(separator: "\n")
    }

    private static func formatTargetResult(_ result: HookTargetResult) -> String {
        if let err = result.error {
            return "\(result.target): 失败，未修改\n  \(result.path)\n  \(err)"
        }
        let status = result.changed
            ? "补齐 \(result.added) 项，更新路径 \(result.updated) 项，跳过 \(result.skipped) 项"
            : "无需修改，已有 Light hook \(result.skipped) 项"
        let backup = result.backupPath.map { "\n  备份: \($0)" } ?? ""
        return "\(result.target): \(status)\n  \(result.path)\(backup)"
    }
}
