import Foundation
import LightEvents

@main
enum LightHookMain {
    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            fputs("Usage: light-hook <claude|codex|antigravity> <event>\n", stderr)
            exit(2)
        }
        let name = args[2]
        let event: RawIncomingEvent?
        let log: String
        switch args[1] {
        case "claude":
            log = "light-hook.log"
            guard let type = ClaudeHook.eventType(name) else {
                fputs("light-hook claude: invalid type \"\(name)\"\n", stderr)
                exit(2)
            }
            event = ClaudeHook.event(type: type, input: HookInput.read())
        case "codex":
            log = "light-codex-hook.log"
            if CodexHook.ignored.contains(name) { return }
            guard let type = CodexHook.types[name] else {
                fputs("light-hook codex: unsupported hook event \"\(name)\"\n", stderr)
                exit(2)
            }
            event = CodexHook.event(type: type, name: name, input: HookInput.read())
        case "antigravity":
            // Always return passive protocol JSON, including on invalid input or delivery failure.
            log = "light-antigravity-hook.log"
            event = AntigravityHook.event(name: name, input: HookInput.read(timeout: 0.7))
        default:
            fputs("light-hook: unsupported adapter \"\(args[1])\"\n", stderr)
            exit(2)
        }
        if var event {
            event.timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date())
            event.terminal = HookInput.terminal()
            event.terminalProvided = true
            let result = EventTransport.post(event)
            HookLog.write(log, message: "post type=\(event.type.rawValue) result=\(result)")
        } else {
            HookLog.write(log, message: "ignored")
        }
        if args[1] == "antigravity" {
            fputs("{}\n", stdout)
            fflush(stdout)
        }
    }
}
