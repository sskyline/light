import Foundation

/// One profile is shared by the listener, lookup adapters, diagnostics and Hook installer.
public struct RuntimeConfiguration: Sendable {
    public let environment: [String: String]
    public let dataDir: String
    public let homeOverride: String?
    public let paths: AgentConfigPaths
    public let port: UInt16
    public let isSmokeTest: Bool

    public var adapterEnvironment: [String: String] { homeOverride == nil ? environment : [:] }
    var pinsPath: String { (dataDir as NSString).appendingPathComponent("pinned-sessions.json") }
    var codexDatabase: String { (paths.codexDir as NSString).appendingPathComponent("state_5.sqlite") }

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, smokeTest: Bool = false) {
        self.environment = environment
        isSmokeTest = smokeTest
        let requested = environment["LIGHT_PORT"].flatMap(UInt16.init)
        if smokeTest {
            // Manual --smoke-test runs must also stay away from the user's profile.
            let testHome = environment["LIGHT_TEST_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let override = testHome.flatMap { $0.isEmpty ? nil : $0 }
            let home = override ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("light-smoke-" + UUID().uuidString).path
            homeOverride = home
            paths = AgentConfigPaths.resolve(homeDir: home, env: [:])
            // Honor shared test paths only when the harness supplies an explicit test home.
            let data = override == nil ? nil : environment["LIGHT_DATA_DIR"]
            dataDir = data ?? (home as NSString).appendingPathComponent("data")
            port = override == nil ? 0 : (requested ?? 0)
        } else {
            homeOverride = nil
            paths = AgentConfigPaths.resolve(env: environment)
            dataDir = environment["LIGHT_DATA_DIR"] ?? DataMigration.defaultDataDir()
            port = requested.flatMap { $0 == 0 ? nil : $0 } ?? LocalHTTPServer.defaultPort
        }
    }
}
