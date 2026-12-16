import Foundation

public struct ServiceStatus: Equatable, Sendable {
    public var running: Bool
    public var status: String
    public var address: String
    public var readOnly: Bool

    public init(running: Bool, status: String, address: String, readOnly: Bool = false) {
        self.running = running
        self.status = status
        self.address = address
        self.readOnly = readOnly
    }
}

public struct HookAssessment: Equatable, Sendable {
    public let text: String
    public let needsAttention: Bool

    public init(_ text: String, needsAttention: Bool = false) {
        self.text = text
        self.needsAttention = needsAttention
    }
}

public struct AdapterConnection: Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var agent: AgentId?
    public var name: String
    public var configured: Bool
    public var status: String
    public var assessment: HookAssessment?
    public var configPath: String?
    public var received: String?

    public init(
        agent: AgentId? = nil,
        name: String,
        configured: Bool,
        status: String,
        configPath: String? = nil,
        received: String? = nil
    ) {
        self.agent = agent
        self.name = name
        self.configured = configured
        self.status = status
        self.configPath = configPath
        self.received = received
    }
}

public struct JumpFailureRecord: Equatable, Sendable {
    public var at: String
    public var target: String
    public var reason: String

    public init(at: String, target: String, reason: String) {
        self.at = at
        self.target = target
        self.reason = reason
    }
}

public struct InstallOutcome: Equatable, Sendable {
    public var ok: Bool
    public var summary: String
    public var detail: String

    public init(ok: Bool, summary: String, detail: String) {
        self.ok = ok
        self.summary = summary
        self.detail = detail
    }
}

public struct ConnectionReport: Equatable, Sendable {
    public var service: ServiceStatus
    public var adapters: [AdapterConnection]
    public var lastFailure: JumpFailureRecord?
    public var lastInstall: InstallOutcome?

    public init(
        service: ServiceStatus,
        adapters: [AdapterConnection],
        lastFailure: JumpFailureRecord? = nil,
        lastInstall: InstallOutcome? = nil
    ) {
        self.service = service
        self.adapters = adapters
        self.lastFailure = lastFailure
        self.lastInstall = lastInstall
    }
}
