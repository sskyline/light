import Foundation

public enum RexNavigation {
    private struct RexClient: Decodable {
        struct Info: Decodable { let kind: String?; let platform: String? }
        struct Principal: Decodable { let transport: String? }
        let client_id: String
        let connection_state: String
        let info: Info?
        let principal: Principal?
        let session_ids: [String]?
    }

    private struct ClientInventory: Decodable {
        let clients: [RexClient]?
    }

    private struct BlockInspect: Decodable {
        struct Block: Decodable { let block_id: String?; let window_id: String? }
        let session_id: String?
        let block: Block?
    }

    private struct BlockList: Decodable {
        struct Block: Decodable {
            let block_id: String
            let window_id: String?
            let creator_name: String
        }
        let blocks: [Block]
    }

    private struct SessionList: Decodable {
        struct Item: Decodable { let session_id: String }
        let sessions: [Item]
    }

    private struct RunCreated: Decodable {
        let window_id: String?
        let block_ids: [String]?
    }

    private struct NewCreated: Decodable {
        let session_id: String?
        let initial_windows: [RunCreated]?
    }

    public struct OpenResult: Equatable, Sendable {
        public let reopened: Bool
        public let session: String
        public let id: String
    }

    public static func installedRexCli() throws -> String {
        let homeApps = (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent("Applications")
        for dir in ["/Applications", homeApps] {
            for app in ["Rex.app", "Rex Beta.app"] {
                let path = ((dir as NSString).appendingPathComponent(app) as NSString)
                    .appendingPathComponent("Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
                if FileManager.default.fileExists(atPath: path) {
                    return path
                }
            }
        }
        throw NavigationError("未找到 Rex 应用内的命令行工具。")
    }

    private static func listLocalClients(inventory: String) -> [RexClient] {
        guard let data = inventory.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(ClientInventory.self, from: data),
              let clients = parsed.clients else {
            return []
        }
        return clients.filter { client in
            client.info?.kind == "app" &&
            client.info?.platform == "macos" &&
            client.principal?.transport == "unix" &&
            client.connection_state == "connected" &&
            Validation.isRexId(client.client_id, kind: "client")
        }
    }

    private static func isServerOffline(_ error: Error) -> Bool {
        let msg = error.localizedDescription.lowercased()
        return msg.contains("no rex server is running") ||
            msg.contains("autostart is disabled") ||
            msg.contains("connection refused") ||
            msg.contains("connect: no such file or directory")
    }

    private static func isClosedPane(_ error: Error) -> Bool {
        let msg = error.localizedDescription
        return msg.range(of: "not found", options: .caseInsensitive) != nil || msg.contains("原 Rex 分屏已关闭")
    }

    private static func isMissingSession(_ error: Error) -> Bool {
        error.localizedDescription.range(of: "session\\b.*not found", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func selectSession(
        rex: ([String]) throws -> String,
        clientId: String,
        session: String,
        windowId: String? = nil
    ) throws {
        var args = ["-C", clientId, "do", "session.select", "session_id=\(session)"]
        if let windowId { args.append("window_id=\(windowId)") }
        do {
            _ = try rex(args)
        } catch {
            let msg = error.localizedDescription
            if msg.range(of: "turn on remote control|remote control is disabled", options: [.regularExpression, .caseInsensitive]) != nil {
                throw NavigationError("请在 Rex → Settings → Server 页底部的 Client Info 中开启 Remote Control，然后再点会话右侧的 ↗ 按钮。")
            }
            throw error
        }
    }

    public static func openOrReopenPane(
        session savedSession: String?,
        block: String,
        resumeArgv: [String]? = nil,
        resumeCwd: String? = nil,
        cli: String? = nil,
        claudeConfigDir: String = AgentConfigPaths.resolve().claudeDir,
        allowUnverifiedRestore: Bool = false,
        exec: ProcessExec = { try ProcessRunner.run(executable: $0, args: $1, timeout: $2) },
        sleepFn: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        onPaneReopened: (((session: String, id: String)) -> Void)? = nil
    ) throws -> OpenResult {
        let rexCli = try cli ?? installedRexCli()
        let hasResume = !(resumeArgv ?? []).isEmpty
        var useAutostart = false

        func rex(_ args: [String]) throws -> String {
            let autostartFlag = useAutostart ? "--autostart=true" : "--autostart=false"
            do {
                return try exec(rexCli, [autostartFlag, "--timeout", "4s"] + args, 5)
            } catch {
                let firstLine = error.localizedDescription.split(separator: "\n").first.map(String.init) ?? "Rex 未能定位分屏。"
                throw NavigationError(firstLine)
            }
        }

        var launchedApp = false
        var localClients: [RexClient] = []

        do {
            let inventory = try rex(["client", "ls", "--json"])
            localClients = listLocalClients(inventory: inventory)
        } catch {
            if !hasResume || !isServerOffline(error) { throw error }
            useAutostart = true
        }

        if localClients.count > 1 {
            throw NavigationError("无法唯一确定本机 Rex 客户端，请检查已连接的 Rex 窗口。")
        }

        if localClients.isEmpty {
            if !hasResume {
                throw NavigationError("无法唯一确定本机 Rex 客户端，请检查已连接的 Rex 窗口。")
            }
            _ = try exec("/usr/bin/open", ["-b", "com.superlogical.rex"], 5)
            launchedApp = true
            for attempt in 0..<25 {
                if attempt > 0 { sleepFn(0.2) }
                do {
                    let inventory = try rex(["client", "ls", "--json"])
                    localClients = listLocalClients(inventory: inventory)
                    if !localClients.isEmpty { break }
                } catch {
                    if !useAutostart && isServerOffline(error) {
                        useAutostart = true
                        continue
                    }
                    throw error
                }
            }
            if localClients.count != 1 {
                throw NavigationError("无法唯一确定本机 Rex 客户端，请检查已连接的 Rex 窗口。")
            }
        }

        let client = localClients[0]

        func focus(session: String, window: String, block: String) throws {
            try selectSession(rex: rex, clientId: client.client_id, session: session, windowId: window)
            _ = try rex(["block", "focus", block, "-s", session, "-w", window])
            if !launchedApp { _ = try exec("/usr/bin/open", ["-b", "com.superlogical.rex"], 5) }
        }

        let target: ResumeSpec? = {
            guard let argv = resumeArgv, argv.count == 3, Validation.isSessionUUID(argv[2]) else { return nil }
            let agent: AgentId
            if argv.starts(with: ["codex", "resume"]) { agent = .codex }
            else if argv.starts(with: ["claude", "--resume"]) { agent = .claudeCode }
            else { return nil }
            return ResumeSpec(agent: agent, sessionId: argv[2], cwd: resumeCwd)
        }()
        // Take one snapshot per jump, only if a pane contains a Codex candidate.
        lazy var owners = (try? exec("/usr/sbin/lsof", ["-nP", "-c", "codex", "-FRn"], 5)).map(RexSessionMatcher.codexThreadOwners) ?? [:]
        var uncertain = false
        func matches(_ target: ResumeSpec, session: String, block: String) -> Bool {
            do {
                let processes = try rex(["block", "call", "-s", session, "-b", block, "process"])
                return try RexSessionMatcher.paneRunsSession(target, processJSON: processes, claudeConfigDir: claudeConfigDir, exec: exec) {
                    owners[$0] ?? []
                }
            } catch {
                uncertain = true
                return false
            }
        }

        var session = savedSession
        var sessionExists = session != nil
        var originalChecked = false
        var location: BlockInspect?
        do {
            // Rex accepts a full block ID as the selector for its current workspace.
            func inspect(in selector: String) throws -> BlockInspect {
                let raw = try rex(["block", "inspect", block, "-s", selector, "--json"])
                return try JSONDecoder().decode(BlockInspect.self, from: Data(raw.utf8))
            }
            do { location = try inspect(in: block) }
            catch {
                // Older Rex versions require a session ID as the selector.
                guard let savedSession else { throw error }
                location = try inspect(in: savedSession)
            }
        } catch {
            if hasResume && isClosedPane(error) { sessionExists = !isMissingSession(error) }
            else if target == nil { throw error }
            // The full inventory below can still locate a resumable session.
        }
        if let location, let owner = location.session_id, Validation.isRexId(owner, kind: "session"),
           location.block?.block_id == block,
           let window = location.block?.window_id, Validation.isRexId(window, kind: "window") {
            session = owner
            sessionExists = true
            originalChecked = true
            if target.map({ matches($0, session: owner, block: block) }) ?? true {
                try focus(session: owner, window: window, block: block)
                return OpenResult(reopened: false, session: owner, id: block)
            }
        }

        guard let argv = resumeArgv, !argv.isEmpty else { throw NavigationError("原 Rex 分屏已关闭。") }

        if let target {
            func inventory<T: Decodable>(_ args: [String], as type: T.Type) -> T? {
                do { return try JSONDecoder().decode(type, from: Data(rex(args).utf8)) }
                catch { uncertain = true; return nil }
            }
            if let list = inventory(["ls", "--short=false", "--json"], as: SessionList.self) {
                sessionExists = list.sessions.contains { $0.session_id == session }
                for item in list.sessions {
                    let sid = item.session_id
                    guard Validation.isRexId(sid, kind: "session") else { uncertain = true; continue }
                    guard let panes = inventory(["block", "ls", "-s", sid, "--json"], as: BlockList.self) else { continue }
                    for pane in panes.blocks where pane.creator_name == "com.superlogical.terminal" {
                        if originalChecked && sid == session && pane.block_id == block { continue }
                        guard let window = pane.window_id, Validation.isRexId(window, kind: "window"),
                              Validation.isRexId(pane.block_id, kind: "block") else { uncertain = true; continue }
                        if matches(target, session: sid, block: pane.block_id) {
                            try focus(session: sid, window: window, block: pane.block_id)
                            return OpenResult(reopened: false, session: sid, id: pane.block_id)
                        }
                    }
                }
            }
            if uncertain && !allowUnverifiedRestore { throw RexSessionLocationUnknown() }
        }

        var flags = ["--json"]
        if let resumeCwd { flags += ["-c", resumeCwd] }
        if target == nil { flags += ["--interactive", "--keep-open", "--"] + argv }

        func createTab() throws -> (String, RunCreated) {
            var destinations = sessionExists ? [session].compactMap { $0 } : []
            if let fallback = client.session_ids?.first(where: { $0 != session && Validation.isRexId($0, kind: "session") }) {
                destinations.append(fallback)
            }
            for destination in destinations {
                let raw: String
                do {
                    try selectSession(rex: rex, clientId: client.client_id, session: destination)
                    let command = target == nil ? ["run"] : ["window", "new"]
                    raw = try rex(command + ["-s", destination] + flags)
                } catch {
                    // The session can disappear before creation. Never repeat a successful create.
                    if isMissingSession(error) { continue }
                    throw error
                }
                return (destination, try JSONDecoder().decode(RunCreated.self, from: Data(raw.utf8)))
            }
            let raw = try rex(["new"] + flags)
            let result = try JSONDecoder().decode(NewCreated.self, from: Data(raw.utf8))
            guard let sid = result.session_id, Validation.isRexId(sid, kind: "session"),
                  let window = result.initial_windows?.first else { throw NavigationError("无法定位新建的 Rex 标签页。") }
            return (sid, window)
        }

        let (newSession, created) = try createTab()
        guard let window = created.window_id, Validation.isRexId(window, kind: "window"),
              let newBlock = created.block_ids?.first, Validation.isRexId(newBlock, kind: "block") else {
            throw NavigationError("无法定位新建的 Rex 标签页。")
        }
        if target != nil {
            // Only send input to the newly created shell. It stays interactive after Claude exits.
            let command = argv.map(SessionNavigation.shellQuote).joined(separator: " ")
            _ = try rex(["send", "-s", newSession, "-w", window, "-b", newBlock, "--", command + "\r"])
        }
        onPaneReopened?((session: newSession, id: newBlock))
        try focus(session: newSession, window: window, block: newBlock)
        return OpenResult(reopened: true, session: newSession, id: newBlock)
    }
}
