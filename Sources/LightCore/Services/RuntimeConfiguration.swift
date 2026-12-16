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
        dataDir = environment["LIGHT_DATA_DIR"] ?? DataMigration.defaultDataDir()
        let home = smokeTest ? environment["LIGHT_TEST_HOME"] : nil
        homeOverride = home
        paths = AgentConfigPaths.resolve(homeDir: home, env: home == nil ? environment : [:])
        let requested = UInt16(environment["LIGHT_PORT"] ?? "") ?? LocalHTTPServer.defaultPort
        port = requested == 0 && !smokeTest ? LocalHTTPServer.defaultPort : requested
    }
}
