import Foundation
import os

/// The diagnostics panel displays whole seconds. Keep at most one delivery on the main queue
/// and the last displayed second for each provider, even during a long burst of tool events.
struct HookActivity: Sendable {
    private var seconds: [AgentId: TimeInterval] = [:]
    private var pending: [AgentId: Date] = [:]

    mutating func record(_ agent: AgentId, at date: Date) -> Bool {
        let second = date.timeIntervalSinceReferenceDate.rounded(.down)
        guard seconds[agent] != second else { return false }
        let schedule = pending.isEmpty
        seconds[agent] = second
        pending[agent] = date
        return schedule
    }

    mutating func takePending() -> [AgentId: Date] {
        defer { pending.removeAll() }
        return pending
    }
}

/// Owns one listener and one writer lease for a single profile. All lifetime decisions
/// are made on the main actor. IO and Hook processing remain on the respective service queues.
@MainActor
public final class AppRuntime {
    public let configuration: RuntimeConfiguration
    public private(set) var status: ServiceStatus
    public var onStatus: ((ServiceStatus) -> Void)?
    public var onSnapshot: ((AppStateSnapshot) -> Void)?
    public var onPresence: ((PresenceState) -> Void)?
    public var onReceived: ((AgentId, String) -> Void)?

    private var server: LocalHTTPServer?
    private var writerLock: Int32 = -1
    private var runID: UUID?
    private var reviews: CodexReviewWatcher?
    public let presence: PresenceWatcher
    public let store: StateStore

    public var listeningPort: UInt16? {
        guard status.running, let server, server.isListening else { return nil }
        let port = server.boundPort
        return port > 0 ? port : nil
    }

    public init(configuration: RuntimeConfiguration, probe: @escaping PresenceWatcher.ProbeClosure = {
        PresenceWatcher.defaultProbe(bundleID: $0)
    }) {
        self.configuration = configuration
        let watcher = PresenceWatcher(probeBundleInstalled: probe)
        presence = watcher
        let database = configuration.codexDatabase
        let support = (configuration.paths.homeDir as NSString).appendingPathComponent("Library/Application Support")
        let claude = ClaudeDesktopLookup(appSupport: support)
        store = StateStore(
            findDesktopTarget: { agent, id, refresh in
                guard watcher.getState().isInstalled(agent: agent) else { return nil }
                let target = DesktopDestinationLookup.lookup(agent: agent, id: id, refresh: refresh,
                                                              codexDatabase: database, claudeLookup: claude)
                return watcher.getState().isInstalled(agent: agent) ? target : nil
            },
            isDesktopInstalled: { watcher.getState().isInstalled($0) }
        )
        status = ServiceStatus(running: false, status: "正在启动", address: "127.0.0.1:\(configuration.port)")
    }

    public func start() {
        guard runID == nil else { return }
        let token = UUID()
        runID = token
        let store = self.store
        store.onStateChanged = { [weak self] snapshot in
            guard let self, self.runID == token else { return }
            self.onSnapshot?(snapshot)
        }
        store.startMetadata(paths: configuration.paths)
        presence.setChangeHandler { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.runID == token else { return }
                self.onPresence?(self.presence.getState())
                self.store.refreshAllDestinations()
            }
        }
        presence.start(probeImmediately: false)
        onPresence?(presence.getState())
        refreshPresence()

        do {
            writerLock = try DirectoryLock.acquire(directory: configuration.dataDir)
        } catch DirectoryLock.LockError.alreadyLocked {
            enterReadOnly("已有 Light 正在使用此数据目录")
            return
        } catch {
            enterReadOnly("无法打开会话数据目录")
            return
        }
        let reviews = CodexReviewWatcher(dbPath: configuration.codexDatabase) { review in
            store.recordCodexDenial(thread: review.thread, turn: review.turn, reason: review.reason)
        }
        self.reviews = reviews
        let activity = OSAllocatedUnfairLock(initialState: HookActivity())
        let listener = LocalHTTPServer(
            store: store, port: configuration.port,
            prepareForRequests: { [path = configuration.pinsPath] in
                // Bind successfully before enabling writes. Restore pins before delivering Hooks.
                store.configurePersistence(pinnedFilePath: path, mode: .readWrite)
            },
            onCodexHook: { reviews.track(thread: $0, turn: $1, event: $2) },
            onReceived: { [weak self] agent in
                guard activity.withLock({ $0.record(agent, at: Date()) }) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runID == token, self.server != nil else { return }
                    for (agent, date) in activity.withLock({ $0.takePending() }) {
                        self.onReceived?(agent, ISO8601Date.formatZhDateTime(date))
                    }
                }
            },
            onState: { [weak self] state in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runID == token, let server = self.server else { return }
                    switch state {
                    case let .listening(port):
                        guard server.isListening else { return }
                        self.setStatus(ServiceStatus(running: true, status: "监听中", address: "127.0.0.1:\(port)"))
                    case let .failed(reason, _):
                        self.enterReadOnly(reason)
                    }
                }
            }
        )
        server = listener
        listener.start()
    }

    public func refreshPresence() {
        DispatchQueue.global(qos: .utility).async { [presence] in presence.probeNow() }
    }

    public func stop() {
        guard runID != nil else { return }
        runID = nil
        store.onStateChanged = nil
        stopListener()
        presence.stop()
        store.stopMetadata()
        store.suspendPersistence()
        DirectoryLock.release(writerLock)
        writerLock = -1
        store.clearAll()
        status = ServiceStatus(running: false, status: "已停止", address: "127.0.0.1:\(configuration.port)")
    }

    private func stopListener() {
        server?.stop()
        server = nil
        reviews?.stopAndWait()
        reviews = nil
    }

    private func enterReadOnly(_ reason: String) {
        stopListener()
        store.configurePersistence(pinnedFilePath: configuration.pinsPath, mode: .readOnly)
        DirectoryLock.release(writerLock)
        writerLock = -1
        setStatus(ServiceStatus(running: false, status: "\(reason)，固定列表只读",
                                address: "127.0.0.1:\(configuration.port)", readOnly: true))
    }

    private func setStatus(_ value: ServiceStatus) {
        status = value
        onStatus?(value)
    }

    deinit {
        server?.stop()
        reviews?.stopAndWait()
        if writerLock >= 0 { store.suspendPersistence() }
        DirectoryLock.release(writerLock)
    }
}
