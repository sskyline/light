import Darwin
import Foundation

public enum HookInstaller {
    /// Copies the bundled `light-hook` binary into `<userDataPath>/hooks/light-hook`
    /// so hook configurations remain stable across app upgrades or DMG moves.
    public static func stageHookBinary(sourceBinaryPath: String, userDataPath: String) throws -> String {
        let fm = FileManager.default
        let hookDir = (userDataPath as NSString).appendingPathComponent("hooks")
        let targetPath = (hookDir as NSString).appendingPathComponent("light-hook")
        try fm.createDirectory(atPath: hookDir, withIntermediateDirectories: true)

        let sourceData = try Data(contentsOf: URL(fileURLWithPath: sourceBinaryPath))
        let existingData = try? Data(contentsOf: URL(fileURLWithPath: targetPath))
        if existingData != sourceData {
            let tmpPath = "\(targetPath).\(UUID().uuidString).tmp"
            try sourceData.write(to: URL(fileURLWithPath: tmpPath), options: .withoutOverwriting)
            defer { try? fm.removeItem(atPath: tmpPath) }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpPath)
            guard rename(tmpPath, targetPath) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetPath)
        }
        return targetPath
    }

    private static func installStandardTarget(
        targetName: String,
        agent: String,
        filePath: String,
        specs: [HookSpec],
        hookBinaryPath: String,
        port: Int
    ) -> HookTargetResult {
        var result = HookTargetResult(target: targetName, path: filePath)
        let loaded = HookConfigurationFile(at: filePath)
        if let err = loaded.error {
            result.error = err
            return result
        }

        var config = loaded.config
        guard var hooks = (config["hooks"] ?? [String: Any]()) as? [String: Any] else {
            result.error = "hooks 不是 JSON object"
            return result
        }
        for spec in specs {
            guard let entry = hooks[spec.event] else { continue }
            guard let groups = entry as? [[String: Any]],
                  groups.allSatisfy({ $0["hooks"] is [[String: Any]] }) else {
                result.error = "hooks.\(spec.event) 的配置组或处理器列表格式异常"
                return result
            }
        }

        for spec in specs {
            let command = buildNativeCommand(hookBinaryPath: hookBinaryPath, agent: agent, arg: spec.arg, port: port)
            var groups = (hooks[spec.event] as? [[String: Any]]) ?? []

            var foundAny = false
            var updatedAny = false
            for gIdx in groups.indices {
                guard var groupHooks = groups[gIdx]["hooks"] as? [[String: Any]] else { continue }
                var groupModified = false
                for hIdx in groupHooks.indices {
                    guard (groupHooks[hIdx]["type"] as? String) == "command",
                          let oldCmd = groupHooks[hIdx]["command"] as? String,
                          isEquivalentHook(command: oldCmd, agent: agent) else {
                        continue
                    }
                    foundAny = true
                    if oldCmd != command && isManagedCommand(oldCmd, agent: agent, arg: spec.arg) {
                        groupHooks[hIdx]["command"] = command
                        groupModified = true
                        updatedAny = true
                    }
                }
                if groupModified {
                    groups[gIdx]["hooks"] = groupHooks
                }
            }

            if foundAny {
                if updatedAny {
                    hooks[spec.event] = groups
                    result.updated += 1
                } else {
                    result.skipped += 1
                }
                continue
            }

            var handler: [String: Any] = [
                "type": "command",
                "command": command
            ]
            if let statusMessage = spec.statusMessage { handler["statusMessage"] = statusMessage }
            if let timeout = spec.timeout { handler["timeout"] = timeout }

            var group: [String: Any] = ["hooks": [handler]]
            if let matcher = spec.matcher { group["matcher"] = matcher }
            groups.append(group)
            hooks[spec.event] = groups
            result.added += 1
        }

        config["hooks"] = hooks
        loaded.save(config, result: &result)
        return result
    }

    public static func installHooks(
        sourceHookBinary: String,
        userDataPath: String,
        port: Int = Int(LocalHTTPServer.defaultPort),
        homeDir: String? = nil,
        env: [String: String]? = nil
    ) -> InstallHooksResult {
        let paths = AgentConfigPaths.resolve(homeDir: homeDir, env: env)
        let hookDir = (userDataPath as NSString).appendingPathComponent("hooks")

        let stagedPath: String
        do {
            stagedPath = try stageHookBinary(sourceBinaryPath: sourceHookBinary, userDataPath: userDataPath)
        } catch {
            let msg = "无法部署 light-hook 二进制：\(error.localizedDescription)"
            return InstallHooksResult(
                claude: HookTargetResult(target: "Claude Code", path: paths.claudeFile, error: msg),
                codex: HookTargetResult(target: "Codex", path: paths.codexFile, error: msg),
                antigravity: HookTargetResult(target: "Antigravity", path: paths.antigravityFile, error: msg),
                hookDir: hookDir
            )
        }

        let claude = installStandardTarget(
            targetName: "Claude Code",
            agent: "claude",
            filePath: paths.claudeFile,
            specs: claudeSpecs,
            hookBinaryPath: stagedPath,
            port: port
        )
        let codex = installStandardTarget(
            targetName: "Codex",
            agent: "codex",
            filePath: paths.codexFile,
            specs: codexSpecs,
            hookBinaryPath: stagedPath,
            port: port
        )
        let antigravity = installAntigravityTarget(
            filePath: paths.antigravityFile,
            hookBinaryPath: stagedPath,
            port: port
        )
        return InstallHooksResult(claude: claude, codex: codex, antigravity: antigravity, hookDir: hookDir)
    }
}
