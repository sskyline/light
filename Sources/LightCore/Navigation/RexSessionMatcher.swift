import Foundation

/// A working directory can contain many chats. Require a unique session identity before focusing a pane.
enum RexSessionMatcher {
    private struct PaneProcess: Decodable {
        struct Entry: Decodable {
            let pid: Int32
            let name: String?
            let path: String?
            let invoked_path: String?
            let argv0: String?

            private var executableNames: [String] {
                [name, path, invoked_path, argv0].compactMap { $0 }.map { ($0 as NSString).lastPathComponent }
            }

            var isCodexExecutable: Bool {
                executableNames.contains { name in
                    name == "codex" || name == "codex.js" ||
                        name.hasPrefix("codex-aarch64-") || name.hasPrefix("codex-x86_64-")
                }
            }

            var isNode: Bool { executableNames.contains("node") }

            var mayRunClaude: Bool {
                let names = executableNames
                return names.contains("claude") || names.contains("node") ||
                    path?.contains("/claude/versions/") == true ||
                    names.contains("cli.js")
            }
        }

        struct Exit: Decodable {}
        let last_exit: Exit?
        let child: Entry?
        let foreground: Entry?
        let ancestors: [Entry]?
    }

    private struct ClaudeSessionRecord: Decodable {
        let pid: Int32
        let sessionId: String
    }

    private struct TerminalProcess {
        let entry: PaneProcess.Entry
        let parent: Int32
        let group: Int32
        let foregroundGroup: Int32

        init?(_ line: Substring) {
            let fields = line.split(maxSplits: 4, whereSeparator: { $0.isWhitespace })
            guard fields.count == 5, let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  let group = Int32(fields[2]), let foregroundGroup = Int32(fields[3]) else { return nil }
            self.parent = parent
            self.group = group
            self.foregroundGroup = foregroundGroup
            self.entry = PaneProcess.Entry(pid: pid, name: nil, path: String(fields[4]), invoked_path: nil, argv0: nil)
        }
    }

    // Rex can return only the login process when the terminal's foreground group has exited.
    private static func terminalProcesses(childPID: Int32, exec: ProcessExec) throws -> [PaneProcess.Entry] {
        let unknown = NavigationError("无法读取 Rex 分屏的终端进程，请稍后重试。")
        let tty = try exec("/bin/ps", ["-p", String(childPID), "-o", "tty="], 5)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tty.isEmpty, tty != "??" else { throw unknown }
        let listing = try exec("/bin/ps", ["-t", tty, "-o", "pid=,ppid=,pgid=,tpgid=,comm="], 5)
        var rows: [Int32: TerminalProcess] = [:]
        for line in listing.split(whereSeparator: \.isNewline) {
            guard let row = TerminalProcess(line) else { throw unknown }
            rows[row.entry.pid] = row
        }
        guard let root = rows[childPID] else { throw unknown }
        let foreground = rows.values.filter { $0.group == root.foregroundGroup }
        let candidates = foreground.isEmpty ? Array(rows.values) : foreground
        var panePIDs = Set<Int32>()
        for candidate in candidates {
            var lineage = Set<Int32>()
            var row = candidate
            while lineage.insert(row.entry.pid).inserted {
                if row.entry.pid == childPID {
                    panePIDs.formUnion(lineage)
                    break
                }
                guard let parent = rows[row.parent] else { break }
                row = parent
            }
        }
        guard !panePIDs.isEmpty else { throw unknown }
        return panePIDs.compactMap { rows[$0]?.entry }
    }

    // lsof emits a process (p), its parent (R), then its open files (n).
    // The CLI can hold a thread lock itself or run a private app-server child that holds it.
    static func codexThreadOwners(_ listing: String) -> [Int32: Set<String>] {
        var result: [Int32: Set<String>] = [:]
        var pid: Int32?
        var parent: Int32?
        for line in listing.split(separator: "\n") {
            let field = line.dropFirst()
            switch line.first {
            case "p":
                pid = Int32(field)
                parent = nil
            case "R":
                parent = Int32(field)
            case "n":
                guard let pid, field.hasSuffix(".lock") else { continue }
                let path = field.split(separator: "/")
                guard path.dropLast().last == "thread-writer-locks", let filename = path.last else { continue }
                let id = String(filename.dropLast(5)).lowercased()
                guard Validation.isSessionUUID(id) else { continue }
                result[pid, default: []].insert(id)
                if let parent { result[parent, default: []].insert(id) }
            default:
                continue
            }
        }
        return result
    }

    static func paneRunsSession(
        _ target: ResumeSpec, processJSON: String, claudeConfigDir: String, exec: ProcessExec,
        codexThreads: (Int32) -> Set<String>
    ) throws -> Bool {
        let unknown = RexSessionLocationUnknown()
        guard let pane = try? JSONDecoder().decode(PaneProcess.self, from: Data(processJSON.utf8)) else { throw unknown }

        let entries: [PaneProcess.Entry]
        let orderedByAncestry: Bool
        if let foreground = pane.foreground, pane.ancestors != nil || foreground.pid == pane.child?.pid {
            entries = [foreground] + (pane.ancestors ?? [])
            orderedByAncestry = true
        } else if pane.foreground == nil && pane.last_exit != nil {
            return false
        } else if let child = pane.child, child.pid > 0 {
            entries = try terminalProcesses(childPID: child.pid, exec: exec)
            orderedByAncestry = false
        } else {
            throw unknown
        }

        let sessionsDir = URL(fileURLWithPath: claudeConfigDir).appendingPathComponent("sessions")
        var foundCandidate = false
        var sessionIDs = Set<String>()
        for entry in entries {
            guard entry.pid > 0, entry.name != nil || entry.path != nil else { throw unknown }
            if target.agent == .codex {
                guard entry.isCodexExecutable else {
                    // A bare Node process may be a wrapper. Its name alone cannot identify a thread.
                    if entry.isNode { foundCandidate = true }
                    continue
                }
                foundCandidate = true
                let ids = codexThreads(entry.pid)
                guard ids.count == 1 else { throw unknown }
                sessionIDs.formUnion(ids)
                continue
            }
            guard entry.mayRunClaude else { continue }
            foundCandidate = true
            let file = sessionsDir.appendingPathComponent("\(entry.pid).json")
            if let data = try? Data(contentsOf: file),
               let record = try? JSONDecoder().decode(ClaudeSessionRecord.self, from: data),
               record.pid == entry.pid, Validation.isSessionUUID(record.sessionId) {
                if orderedByAncestry {
                    return record.sessionId.caseInsensitiveCompare(target.sessionId) == .orderedSame
                }
                sessionIDs.insert(record.sessionId.lowercased())
            }
        }
        if !foundCandidate { return false }
        guard sessionIDs.count == 1 else { throw unknown }
        return sessionIDs.contains(target.sessionId.lowercased())
    }
}
