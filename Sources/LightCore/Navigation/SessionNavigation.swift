import Foundation

public enum SessionNavigation {
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func buildResumeCommand(
        _ resume: ResumeSpec?,
        dirExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> ValidatedResumeCommand? {
        guard let resume, resume.agent.isResumable, Validation.isSessionUUID(resume.sessionId) else {
            return nil
        }
        let argv = resume.agent == .claudeCode
            ? ["claude", "--resume", resume.sessionId]
            : ["codex", "resume", resume.sessionId]

        var validCwd: String?
        if let rawCwd = Validation.sanitizeCwd(resume.cwd), dirExists(rawCwd) {
            validCwd = rawCwd
        }
        let quotedArgv = argv.map(shellQuote).joined(separator: " ")
        let shellCmd = validCwd.map { "cd -- \(shellQuote($0)) && \(quotedArgv)" } ?? quotedArgv
        return ValidatedResumeCommand(argv: argv, cwd: validCwd, shellCommand: shellCmd)
    }

    public static func resolveJumpTarget(
        agent: AgentId,
        sessionUUID: String?,
        terminal: TerminalPayload?
    ) -> JumpTarget? {
        if let host = SessionHost(terminal) { return host.target }
        if agent == .codex, let id = sessionUUID, Validation.isSessionUUID(id) {
            return .codex(id: id)
        }
        return nil
    }

    public static func validatePersistedJump(agent: AgentId, target: JumpTarget?) -> JumpTarget? {
        guard let target else { return nil }
        switch target {
        case .rex, .ghostty, .iterm:
            return SessionHost(target: target)?.target
        case .codex(let id):
            guard agent == .codex, Validation.isSessionUUID(id) else { return nil }
            return .codex(id: id.lowercased())
        case .antigravityApp:
            return agent == .antigravity ? .antigravityApp : nil
        case .claudeDesktop(let id):
            guard agent == .claudeCode, Validation.isClaudeDesktopId(id) else { return nil }
            return .claudeDesktop(id: id)
        }
    }

    public static func openOrReopenJumpTarget(
        _ target: JumpTarget,
        resume: ResumeSpec? = nil,
        exec: ProcessExec = { try ProcessRunner.run(executable: $0, args: $1, timeout: $2) },
        dirExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        },
        rexCli: String? = nil,
        claudeConfigDir: String = AgentConfigPaths.resolve().claudeDir,
        allowUnverifiedRestore: Bool = false,
        sleepFn: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        onTargetUpdated: ((JumpTarget) -> Void)? = nil
    ) throws -> OpenJumpResult {
        let validatedResume = buildResumeCommand(resume, dirExists: dirExists)

        switch target {
        case .rex(let session, let block):
            let res = try RexNavigation.openOrReopenPane(
                session: session,
                block: block,
                resumeArgv: validatedResume?.argv,
                resumeCwd: validatedResume?.cwd,
                cli: rexCli,
                claudeConfigDir: claudeConfigDir,
                allowUnverifiedRestore: allowUnverifiedRestore,
                exec: exec,
                sleepFn: sleepFn
            ) { reopened in
                onTargetUpdated?(.rex(session: reopened.session, id: reopened.id))
            }
            let updated: JumpTarget? = (res.reopened || res.session != session || res.id != block)
                ? .rex(session: res.session, id: res.id)
                : nil
            if !res.reopened, let updated { onTargetUpdated?(updated) }
            return OpenJumpResult(opened: true, reopened: res.reopened, updatedTarget: updated)

        case .antigravityApp:
            _ = try exec("/usr/bin/open", ["-b", SwitchTarget.antigravity.bundleID], 15)
            return OpenJumpResult(opened: true)

        case .claudeDesktop(let id):
            let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            _ = try exec("/usr/bin/open", ["-b", SwitchTarget.claudeCode.bundleID, "claude://claude.ai/epitaxy/\(encoded)"], 15)
            return OpenJumpResult(opened: true)

        case .codex(let id):
            _ = try exec("/usr/bin/open", ["-b", SwitchTarget.codex.bundleID, "codex://threads/\(id)"], 15)
            return OpenJumpResult(opened: true)

        case .ghostty(let surfaceId):
            let stdout = try exec("/usr/bin/osascript", [
                "-e", TerminalScripts.ghostty,
                surfaceId,
                validatedResume?.cwd ?? "",
                validatedResume?.shellCommand ?? ""
            ], 15)
            let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("reopened:") {
                let newSurface = String(trimmed.dropFirst("reopened:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                let updated: JumpTarget? = Validation.isSessionUUID(newSurface) ? .ghostty(id: newSurface) : nil
                if let updated { onTargetUpdated?(updated) }
                return OpenJumpResult(opened: true, reopened: true, updatedTarget: updated)
            }
            return OpenJumpResult(opened: true)

        case .iterm(let paneId):
            guard let guid = Validation.isSessionUUID(paneId) ? paneId : Validation.extractItermGUID(paneId) else {
                throw NavigationError("无效的 iTerm2 会话标识。")
            }
            let stdout = try exec("/usr/bin/osascript", [
                "-e", TerminalScripts.iterm,
                guid,
                validatedResume?.shellCommand ?? ""
            ], 15)
            let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("reopened:") {
                let newPane = String(trimmed.dropFirst("reopened:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                let updated: JumpTarget? = Validation.extractItermGUID(newPane) != nil ? .iterm(id: newPane) : nil
                if let updated { onTargetUpdated?(updated) }
                return OpenJumpResult(opened: true, reopened: true, updatedTarget: updated)
            }
            return OpenJumpResult(opened: true)
        }
    }
}
