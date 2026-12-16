import Foundation

struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if !condition() {
        let loc = "\((String(describing: file) as NSString).lastPathComponent):\(line)"
        throw TestFailure(message: message.isEmpty ? "Assertion failed at \(loc)" : "\(message) (\(loc))")
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if a != b {
        let loc = "\((String(describing: file) as NSString).lastPathComponent):\(line)"
        let prefix = message.isEmpty ? "" : "\(message): "
        throw TestFailure(message: "\(prefix)expected \(b), got \(a) (\(loc))")
    }
}

func require<T>(_ value: T?, _ message: String = "unexpected nil", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let value else {
        let loc = "\((String(describing: file) as NSString).lastPathComponent):\(line)"
        throw TestFailure(message: "\(message) (\(loc))")
    }
    return value
}

// The suites are synchronous. Some exercise AppKit's run loop and the main-actor service lifetime.
typealias LightTest = (String, @MainActor () throws -> Void)

@main @MainActor
struct LightTestRunner {
    static func main() {
        if CommandLine.arguments.dropFirst() == ["--benchmark"] {
            do { try SessionBenchmarks.run() }
            catch {
                fputs("Benchmark failed: \(error)\n", stderr)
                exit(1)
            }
            return
        }

        let registered: [LightTest] =
            SessionGroupTests.allTests +
            SubagentTests.allTests +
            StateStoreTests.allTests +
            SessionInvariantTests.allTests +
            SessionEngineTests.allTests +
            SessionStressTests.allTests +
            MetadataTests.allTests +
            AppRuntimeTests.allTests +
            PinRegressionTests.allTests +
            PanelPlacementTests.allTests +
            ProgressOrderTests.allTests +
            HTTPAndHookTests.allTests +
            EventContractTests.allTests +
            HookDiagnosticsTests.allTests +
            HTTPParserRegressionTests.allTests +
            NavigationAndLookupTests.allTests +
            NavigationRequestTests.allTests +
            ProcessRunnerRegressionTests.allTests +
            LaunchAndTitleTests.allTests +
            LightHookCLITests.allTests

        let prefixes = CommandLine.arguments.dropFirst()
        let cases = registered.filter { name, _ in
            prefixes.isEmpty || prefixes.contains(where: { name.hasPrefix($0) })
        }
        guard !cases.isEmpty else {
            fputs("No test matches the supplied name prefixes.\n", stderr)
            exit(2)
        }
        var passed = 0
        var failed = 0
        for (name, fn) in cases {
            fputs("  RUN   \(name)...\n", stderr)
            do {
                try fn()
                passed += 1
                print("  PASS  \(name)")
                fflush(stdout)
            } catch {
                failed += 1
                fputs("  FAIL  \(name): \(error)\n", stderr)
            }
        }
        print("\nRan \(cases.count) tests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
