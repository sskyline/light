import AppKit
import LightCore

@MainActor
enum SmokeTest {
    /// Use the real listener, storage and Hook handlers without a menu, windows or input events.
    static func runHeadless() -> Never {
        let runtime = AppRuntime(configuration: RuntimeConfiguration(smokeTest: true), probe: { _ in false })
        runtime.onStatus = { _ in
            guard NSApp == nil else {
                fputs("Headless smoke test unexpectedly started NSApplication\n", stderr)
                exit(1)
            }
            FileHandle.standardOutput.write(Data("LIGHT_SMOKE_HEADLESS=1\n".utf8))
        }
        reportStatus(of: runtime)
        runtime.start()
        return withExtendedLifetime(runtime) { dispatchMain() }
    }

    static func reportStatus(of runtime: AppRuntime) {
        let original = runtime.onStatus
        runtime.onStatus = { [weak runtime] status in
            original?(status)
            if let port = runtime?.listeningPort {
                FileHandle.standardOutput.write(Data("LIGHT_TEST_PORT=\(port)\n".utf8))
            } else if status.readOnly {
                FileHandle.standardOutput.write(Data("LIGHT_TEST_READ_ONLY=1\n".utf8))
            }
        }
    }
}
