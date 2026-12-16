import Foundation

extension HookInstaller {
    static func codexDiagnosticCommands(at path: String) -> [HookDiagnostics.Command: Int]? {
        let loaded = HookConfigurationFile(at: path)
        guard loaded.error == nil else { return nil }
        let hooks = loaded.config["hooks"] as? [String: Any] ?? [:]
        var expected: [HookDiagnostics.Command: Int] = [:]
        for spec in codexSpecs {
            let groups = hooks[spec.event] as? [[String: Any]] ?? []
            for group in groups {
                for handler in group["hooks"] as? [[String: Any]] ?? [] {
                    if handler["type"] as? String == "command", let command = handler["command"] as? String,
                       isEquivalentHook(command: command, agent: "codex") {
                        expected[.init(event: spec.event.lowercased(), text: command), default: 0] += 1
                    }
                }
            }
        }
        return expected
    }

    public static func readHookConnections(homeDir: String? = nil, env: [String: String]? = nil, claudeWorkspace: String? = nil) -> [AdapterConnection] {
        let paths = AgentConfigPaths.resolve(homeDir: homeDir, env: env)
        let targets: [(agent: AgentId, name: String, file: String, events: [String], cliAgent: String)] = [
            (.claudeCode, "Claude Code", paths.claudeFile, claudeSpecs.map(\.event), "claude"),
            (.codex, "Codex", paths.codexFile, codexSpecs.map(\.event), "codex"),
            (.antigravity, "Antigravity", paths.antigravityFile, antigravityEvents, "antigravity")
        ]

        return targets.map { target in
            let loaded = HookConfigurationFile(at: target.file)
            let status: String
            var assessment: HookAssessment?
            var configured = false
            if loaded.error != nil {
                assessment = HookAssessment("无法核实 Hook 状态", needsAttention: true)
                status = "配置无法读取"
            } else {
                func countEvents(activeOnly: Bool) -> Int {
                    if target.agent == .antigravity {
                        return target.events.filter { event in
                            hasAntigravityHook(in: loaded.config, event: event, activeOnly: activeOnly)
                        }.count
                    }
                    if activeOnly && (loaded.config["disableAllHooks"] as? Bool) == true {
                        return 0
                    }
                    let hooksDict = loaded.config["hooks"] as? [String: Any]
                    return target.events.filter { event in
                        guard let groups = hooksDict?[event] as? [[String: Any]] else { return false }
                        return groups.contains { group in
                            guard let handlers = group["hooks"] as? [[String: Any]] else { return false }
                            return handlers.contains { h in
                                (h["type"] as? String) == "command" &&
                                (h["command"] as? String).map {
                                    isEquivalentHook(command: $0, agent: target.cliAgent)
                                } == true
                            }
                        }
                    }.count
                }

                let active = countEvents(activeOnly: true)
                let installed = countEvents(activeOnly: false)
                configured = active == target.events.count
                if configured {
                    status = "Hook 已配置"
                } else if active > 0 {
                    status = "部分已配置（\(active)/\(target.events.count)）"
                } else if installed > 0 {
                    status = "Hook 已禁用"
                } else {
                    status = "未找到 Light Hook"
                }
                if installed > 0 {
                    switch target.agent {
                    case .claudeCode:
                        assessment = HookDiagnostics.claudeWorkspaceTrust(paths: paths, workspace: claudeWorkspace)
                    case .antigravity:
                        assessment = HookAssessment("全局开关已启用 \(active)/\(installed) 个事件", needsAttention: active < installed)
                    default: break
                    }
                }
            }

            var connection = AdapterConnection(
                agent: target.agent,
                name: target.name,
                configured: configured,
                status: status,
                configPath: AgentConfigPaths.formatDisplayPath(target.file, homeDir: paths.homeDir)
            )
            connection.assessment = assessment
            return connection
        }
    }

    private static func hasAntigravityHook(in config: [String: Any], event: String, activeOnly: Bool) -> Bool {
        for (_, val) in config {
            guard let entry = val as? [String: Any] else { continue }
            if activeOnly && (entry["enabled"] as? Bool) == false { continue }
            guard let items = entry[event] as? [Any] else { continue }
            for item in items {
                guard let dict = item as? [String: Any] else { continue }
                let handlers: [[String: Any]]
                if event == "PostToolUse", let nested = dict["hooks"] as? [[String: Any]] {
                    handlers = nested
                } else {
                    handlers = [dict]
                }
                for h in handlers {
                    let type = h["type"] as? String
                    if (type == nil || type == "command"),
                       let cmd = h["command"] as? String,
                       isEquivalentHook(command: cmd, agent: "antigravity") {
                        return true
                    }
                }
            }
        }
        return false
    }
}
