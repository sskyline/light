import AppKit
import LightCore

@main
struct LightMain {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--install-hooks") {
            runCLIInstallHooks()
            return
        }
        if args.contains("--check-hooks") {
            runCLICheckHooks()
            return
        }
        // The default packaged-app check must never enter AppKit's window lifecycle.
        if args.contains("--smoke-test") {
            SmokeTest.runHeadless()
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(smokeUI: args.contains("--smoke-ui"))
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    private static func runCLIInstallHooks() {
        let config = RuntimeConfiguration()
        guard let hookBinary = BundledHook.locate() else {
            fputs("Error: could not locate light-hook binary\n", stderr)
            exit(1)
        }
        let res = HookInstaller.installHooks(sourceHookBinary: hookBinary, userDataPath: config.dataDir, port: Int(config.port))
        print(HookInstaller.formatInstallResult(res))
        let hasError = res.claude.error != nil || res.codex.error != nil || res.antigravity.error != nil
        exit(hasError ? 1 : 0)
    }

    private static func runCLICheckHooks() {
        let connections = HookInstaller.readHookConnections()
        for c in connections {
            print("\(c.name): \(c.status) (\(c.configPath ?? ""))")
        }
        exit(0)
    }
}

enum BundledHook {
    static func locate() -> String? {
        let fm = FileManager.default
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("light-hook").path
            if fm.isExecutableFile(atPath: sibling) { return sibling }
        }
        if let resURL = Bundle.main.resourceURL {
            let inRes = resURL.appendingPathComponent("light-hook").path
            if fm.isExecutableFile(atPath: inRes) { return inRes }
        }
        let argv0 = CommandLine.arguments.first ?? ""
        if !argv0.isEmpty {
            let dir = (argv0 as NSString).deletingLastPathComponent
            let candidate = (dir as NSString).appendingPathComponent("light-hook")
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
