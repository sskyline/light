import Foundation

extension HookInstaller {
    static func installAntigravityTarget(
        filePath: String,
        hookBinaryPath: String,
        port: Int
    ) -> HookTargetResult {
        var result = HookTargetResult(target: "Antigravity", path: filePath)
        let loaded = HookConfigurationFile(at: filePath)
        if let err = loaded.error {
            result.error = err
            return result
        }
        var config = loaded.config
        if let existing = config[antigravityHookName], !(existing is [String: Any]) {
            result.error = "\(antigravityHookName) 不是 JSON object，未修改"
            return result
        }
        for event in antigravityEvents {
            if let val = (config[antigravityHookName] as? [String: Any])?[event], !(val is [Any]) {
                result.error = "\(antigravityHookName).\(event) 不是数组，未修改"
                return result
            }
        }

        for event in antigravityEvents {
            let command = buildNativeCommand(hookBinaryPath: hookBinaryPath, agent: "antigravity", arg: event, port: port)
            var foundAny = false
            var updatedAny = false

            for (entryKey, entryVal) in config {
                guard var entryDict = entryVal as? [String: Any],
                      var eventItems = entryDict[event] as? [Any] else { continue }
                var entryModified = false

                for i in eventItems.indices {
                    if event == "PostToolUse",
                       var group = eventItems[i] as? [String: Any],
                       var groupHooks = group["hooks"] as? [[String: Any]] {
                        var grpChanged = false
                        for hIdx in groupHooks.indices {
                            let type = groupHooks[hIdx]["type"] as? String
                            guard (type == nil || type == "command"),
                                  let oldCmd = groupHooks[hIdx]["command"] as? String,
                                  isEquivalentHook(command: oldCmd, agent: "antigravity") else {
                                continue
                            }
                            foundAny = true
                            if oldCmd != command && isManagedCommand(oldCmd, agent: "antigravity", arg: event) {
                                groupHooks[hIdx]["command"] = command
                                grpChanged = true
                                updatedAny = true
                            }
                        }
                        if grpChanged {
                            group["hooks"] = groupHooks
                            eventItems[i] = group
                            entryModified = true
                        }
                    } else if var handler = eventItems[i] as? [String: Any] {
                        let type = handler["type"] as? String
                        guard (type == nil || type == "command"),
                              let oldCmd = handler["command"] as? String,
                              isEquivalentHook(command: oldCmd, agent: "antigravity") else {
                            continue
                        }
                        foundAny = true
                        if oldCmd != command && isManagedCommand(oldCmd, agent: "antigravity", arg: event) {
                            handler["command"] = command
                            eventItems[i] = handler
                            entryModified = true
                            updatedAny = true
                        }
                    }
                }

                if entryModified {
                    entryDict[event] = eventItems
                    config[entryKey] = entryDict
                }
            }

            if foundAny {
                if updatedAny { result.updated += 1 }
                else { result.skipped += 1 }
                continue
            }

            let handler: [String: Any] = [
                "type": "command",
                "command": command,
                "timeout": 3
            ]
            let item: Any = (event == "PostToolUse") ? ["matcher": "*", "hooks": [handler]] : handler
            var namedHook = (config[antigravityHookName] as? [String: Any]) ?? [:]
            var previous = (namedHook[event] as? [Any]) ?? []
            previous.append(item)
            namedHook[event] = previous
            config[antigravityHookName] = namedHook
            result.added += 1
        }

        loaded.save(config, result: &result)
        return result
    }
}
