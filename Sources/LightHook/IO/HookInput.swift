import Foundation
import LightEvents

enum HookInput {
    typealias Fields = [String: Any]

    static func read(timeout: TimeInterval = 0.8, maxBytes: Int = 1024 * 1024) -> Fields {
        if isatty(STDIN_FILENO) != 0 { return [:] }
        let fd = STDIN_FILENO
        var data = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout

        // Set non-blocking so we can respect wall-clock timeout cleanly.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var buf = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remainingMs = max(1, Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            let ready = poll(&pfd, 1, remainingMs)
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 { break }
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxBytes { return [:] }
                data.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno != EAGAIN && errno != EWOULDBLOCK {
                break
            }
        }
        return (try? JSONSerialization.jsonObject(with: data) as? Fields) ?? [:]
    }

    static func terminal() -> TerminalPayload? {
        let env = ProcessInfo.processInfo.environment
        if env["TMUX"]?.isEmpty == false || env["STY"]?.isEmpty == false || env["SSH_CONNECTION"]?.isEmpty == false {
            return nil
        }
        if let block = env["REX_BLOCK"], !block.isEmpty {
            var terminal = TerminalPayload(kind: "rex", id: block)
            if let session = env["REX_SESSION"], !session.isEmpty { terminal.session = session }
            return terminal
        }
        if env["TERM_PROGRAM"] == "iTerm.app",
           let id = env["ITERM_SESSION_ID"], !id.isEmpty {
            return TerminalPayload(kind: "iterm", id: id)
        }
        if env["TERM_PROGRAM"] == "ghostty",
           let id = env["GHOSTTY_SURFACE_ID"], !id.isEmpty {
            return TerminalPayload(kind: "ghostty", id: id)
        }
        return nil
    }

    static func workspace(_ input: Fields) -> String {
        let cwd = (input["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cwd, !cwd.isEmpty { return cwd }
        return FileManager.default.currentDirectoryPath
    }

    /// Bound both grapheme count and encoded size. A single displayed emoji may be many bytes.
    static func summary(_ value: String?, limit: Int, suffix: String = "…") -> String? {
        guard let value else { return nil }
        var remainingBytes = 4096
        let prefix = value.prefix(limit).prefix { character in
            remainingBytes -= character.utf8.count
            return remainingBytes >= 0
        }
        return prefix.endIndex == value.endIndex ? value : String(prefix) + suffix
    }
}
