import Foundation

public final class StateStore: @unchecked Sendable {
    public enum PersistenceMode: Sendable {
        case readOnly
        case readWrite
    }

    public typealias DesktopTargetFinder = @Sendable (_ agent: AgentId, _ id: String, _ refresh: Bool) -> JumpTarget?
    public typealias DesktopInstalledChecker = @Sendable (_ app: SwitchTarget) -> Bool

    public static let doneLingerSeconds = Timeouts.default.doneLingerSeconds
    public static let errorLingerSeconds = Timeouts.default.errorLingerSeconds
    public static let staleWorkingSeconds = Timeouts.default.staleWorkingSeconds
    public static let staleToolWorkingSeconds = Timeouts.default.staleToolWorkingSeconds
    public static let staleWaitingSeconds = Timeouts.default.staleWaitingSeconds
    public static let subagentStaleWorkingSeconds = Timeouts.default.subagentStaleWorkingSeconds
    public static let idleGCSeconds = Timeouts.default.idleGCSeconds
    public typealias Timeouts = SessionTimeouts
    public static let recentCap = SessionEngine.recentCap
    public static let subagentCap = SessionEngine.subagentCap
    public static let publishIntervalSeconds: TimeInterval = 0.75

    // The serial queue owns the engine, scheduler, destination cache and publication state.
    // User callbacks run outside the queue. Desktop I/O never runs on this queue.
    let queue = DispatchQueue(label: "com.light.state-store")
    let lookupQueue = DispatchQueue(label: "com.light.desktop-lookup", attributes: .concurrent)
    private(set) var engine: SessionEngine
    var destinations: SessionDestinations
    private lazy var deadlines = DeadlineScheduler<String>(queue: queue) { [weak self] in self?.expireDeadlines() }
    private var pendingPublish: DispatchWorkItem?
    private var lastPublishedAt: TimeInterval?
    private var delivering = false
    private var nextDelivery: DeliveryPriority?

    private enum DeliveryPriority { case normal, immediate }
    private let pins = PinStorage()
    private var coordinator: SessionCoordinator?
    private var changeHandler: (@MainActor @Sendable (AppStateSnapshot) -> Void)?
    private var eventHandler: (@Sendable (LightEvent) -> Void)?
    let onLookupJoined: (@Sendable (String) -> Void)?
    let onLookupCompleted: (@Sendable (String) -> Void)?

    public var onStateChanged: (@MainActor @Sendable (AppStateSnapshot) -> Void)? {
        get { queue.sync { changeHandler } }
        set {
            queue.sync {
                pendingPublish?.cancel()
                pendingPublish = nil
                nextDelivery = nil
                lastPublishedAt = nil
                changeHandler = newValue
            }
        }
    }

    public var onEvent: (@Sendable (LightEvent) -> Void)? {
        get { queue.sync { eventHandler } }
        set { queue.sync { eventHandler = newValue } }
    }

    public init(
        findDesktopTarget: DesktopTargetFinder? = nil,
        isDesktopInstalled: DesktopInstalledChecker? = nil,
        pinnedFilePath: String? = nil,
        timeouts: Timeouts = .default,
        onLookupJoined: (@Sendable (String) -> Void)? = nil,
        onLookupCompleted: (@Sendable (String) -> Void)? = nil
    ) {
        self.engine = SessionEngine(timeouts: timeouts)
        self.destinations = SessionDestinations(finder: findDesktopTarget, installed: isDesktopInstalled)
        self.onLookupJoined = onLookupJoined
        self.onLookupCompleted = onLookupCompleted
        if let pinnedFilePath { configurePersistence(pinnedFilePath: pinnedFilePath, mode: .readWrite) }
    }

    private static func now() -> SessionTime {
        SessionTime(wall: Date(), uptime: ProcessInfo.processInfo.systemUptime)
    }

    public func startMetadata(paths: AgentConfigPaths) {
        startMetadata(reader: LocalMetadataReader(paths: paths))
    }

    func startMetadata(reader: any MetadataReading) {
        queue.sync {
            coordinator?.stop()
            coordinator = SessionCoordinator(queue: queue, reader: reader) { [weak self] actions in
                self?.applyBatch(actions, at: Self.now(), metadataChanged: true)
            }
            var initial = SessionChanges()
            initial.touched = Set(engine.order)
            coordinator?.observe(initial, sessions: engine.sessions)
        }
    }

    public func setPanelTitlesVisible(_ visible: Bool) {
        queue.async { [weak self] in self?.coordinator?.showTitles(visible) }
    }

    public func stopMetadata() {
        queue.sync {
            coordinator?.stop()
            coordinator = nil
        }
    }

    private func expireDeadlines() {
        let now = Self.now()
        let expired = deadlines.due(at: now.uptime)
        applyBatch(expired.map(SessionInput.deadline), at: now)
    }

    // Both background lookups and simultaneous expiries publish one coherent state.
    private func applyBatch(_ actions: [SessionInput], at now: SessionTime, metadataChanged: Bool = false) {
        var batch = SessionChanges()
        for action in actions {
            let change = engine.reduce(action, at: now)
            batch.touched.formUnion(change.touched)
            batch.removed.formUnion(change.removed)
            batch.savePins = batch.savePins || change.savePins
        }
        batch.immediate = true
        if batch.changed { apply(batch) } else if metadataChanged { publish(immediate: true) }
    }

    public func getState() -> AppStateSnapshot {
        queue.sync { snapshot() }
    }

    public func getTitleSession(key: String) -> (agent: AgentId, id: String)? {
        queue.sync {
            guard let identity = engine.sessions[key]?.identity, let id = identity.metadataID else { return nil }
            return (identity.agent, id)
        }
    }

    @discardableResult
    public func ingest(_ rawEvent: RawIncomingEvent) -> LightEvent {
        receive(rawEvent).event
    }

    func receive(_ rawEvent: RawIncomingEvent) -> (event: LightEvent, accepted: Bool) {
        let (event, accepted, callback, write) = queue.sync {
            let changes = engine.reduce(.hook(rawEvent), at: Self.now())
            let write = apply(changes)
            // Even an ignored event receives a normalized reply under the original HTTP contract.
            guard let event = changes.event else { preconditionFailure("Missing Hook event") }
            return (event, changes.changed, eventHandler, write)
        }
        // A pinned turn boundary is durable on return. Do not hold the state queue during I/O.
        if rawEvent.type.isMilestone { write?.wait() }
        callback?(event)
        return (event, accepted)
    }

    public func adoptSessionAsSubagent(childKey: String, parentSessionId: String, name: String?) {
        send(.adopt(child: childKey, parentID: parentSessionId, name: name))
    }

    public func ignoreSession(key: String) { send(.ignore(key)) }

    public func recordCodexDenial(thread: String, turn: String? = nil, reason: String?) {
        send(.denial(thread: thread, turn: turn, reason: reason))
    }

    /// Queue panel actions in input order. The UI does not wait for file writes.
    /// suspendPersistence() runs on this same queue and drains any submitted edits before unlock.
    public func submit(_ edit: SessionEdit) {
        queue.async { [self] in _ = commit(edit) }
    }

    public func acknowledgeApproval(key: String, id: Int) {
        queue.sync { _ = commit(.acknowledge(key: key, approvalIDs: [id])) }
    }

    /// A slow jump may complete after a new denial. Confirm only what was visible on click.
    public func finishNavigation(_ request: NavigationRequest, acknowledge: Bool) -> Bool {
        queue.sync {
            guard destinations.entries[request.key]?.token == request.token else { return false }
            if acknowledge && !request.approvalIDs.isEmpty {
                _ = commit(.acknowledge(key: request.key, approvalIDs: request.approvalIDs))
            }
            return true
        }
    }

    public func acknowledgeAllApprovals(key: String) {
        queue.sync { _ = commit(.acknowledge(key: key, approvalIDs: nil)) }
    }

    @discardableResult
    public func setPinned(key: String, pinned: Bool) -> Bool {
        queue.sync { commit(.pin(key: key, pinned: pinned)) }
    }

    public func clearEvents() { queue.sync { _ = commit(.clearEvents) } }
    public func removeSession(key: String) { queue.sync { _ = commit(.remove(key)) } }

    public func clearAll() {
        queue.sync {
            var changes = SessionChanges()
            changes.removed = Set(engine.order)
            changes.immediate = true
            engine = SessionEngine(timeouts: engine.timeouts)
            apply(changes)
        }
    }

    private func send(_ input: SessionInput) {
        let write = queue.sync {
            let changes = engine.reduce(input, at: Self.now())
            return apply(changes)
        }
        if case .adopt = input { write?.wait() }
    }

    // A user-visible pin or removal is committed to disk before we publish it.
    private func commit(_ edit: SessionEdit) -> Bool {
        var candidate = engine
        var changes = candidate.reduce(.edit(edit), at: Self.now())
        guard changes.changed else { return false }
        if changes.savePins {
            guard pins.commit(snapshotPins(from: candidate)) else {
                publish(immediate: true)
                return false
            }
            changes.savePins = false
        }
        engine = candidate
        apply(changes)
        return true
    }

    @discardableResult
    private func apply(_ changes: SessionChanges) -> DispatchWorkItem? {
        guard changes.changed else { return nil }
        for key in changes.removed {
            deadlines.set(nil, for: key)
            destinations.entries.removeValue(forKey: key)
        }
        coordinator?.observe(changes, sessions: engine.sessions)
        var save = changes.savePins
        if let host = changes.host, let record = engine.sessions[host.key],
           destinations.observe(host, identity: record.identity), record.isPinned { save = true }
        for key in changes.touched {
            guard let session = engine.sessions[key] else { continue }
            deadlines.set(session.nextDeadline, for: key)
            if destinations.shouldDiscover(session) { startLookup(key: key, refresh: false) }
        }
        let write = save ? schedulePinSave() : nil
        publish(immediate: changes.immediate)
        return write
    }

    private func snapshot() -> AppStateSnapshot {
        let sessions = engine.order.compactMap { engine.sessions[$0] }.map { record in
            var state = record.snapshot()
            state.jumpTarget = destinations.target(for: record)?.kind
            return state
        }.sorted { $0.status.priority < $1.status.priority }
        var snapshot = AppStateSnapshot(sessions: sessions, pinWarning: pins.warning)
        snapshot.metadata = coordinator?.values ?? [:]
        return snapshot
    }

    func publish(immediate: Bool) {
        guard let callback = changeHandler else { return }
        // A busy main thread may fall behind the Hook stream. Keep one in-flight snapshot
        // and the highest priority of changes since it was taken. Events still arrive individually.
        if delivering {
            if immediate || nextDelivery == nil { nextDelivery = immediate ? .immediate : .normal }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = (lastPublishedAt ?? -.infinity) + Self.publishIntervalSeconds - now
        if immediate || remaining <= 0 {
            pendingPublish?.cancel()
            pendingPublish = nil
            lastPublishedAt = now
            let snapshot = snapshot()
            delivering = true
            DispatchQueue.main.async { [weak self] in
                callback(snapshot)
                self?.queue.async { [weak self] in self?.didDeliver() }
            }
        } else if pendingPublish == nil {
            let item = DispatchWorkItem { [weak self] in self?.publish(immediate: true) }
            pendingPublish = item
            queue.asyncAfter(deadline: .now() + remaining, execute: item)
        }
    }

    private func didDeliver() {
        delivering = false
        guard let priority = nextDelivery else { return }
        nextDelivery = nil
        publish(immediate: priority == .immediate)
    }

    public func configurePersistence(pinnedFilePath: String, mode: PersistenceMode) {
        queue.sync {
            let loaded = pins.attach(path: pinnedFilePath, mode: mode)
            for (key, target) in loaded.targets { destinations.restore(target, for: key) }
            let changes = engine.restore(loaded.records)
            if changes.changed { apply(changes) } else { publish(immediate: true) }
        }
    }

    public func suspendPersistence() {
        queue.sync { pins.detach() }
    }

    private func snapshotPins(from source: SessionEngine) -> [SessionPin] {
        source.order.compactMap { key in
            guard let session = source.sessions[key], session.isPinned else { return nil }
            return SessionPin(session, jump: destinations.entries[key]?.host?.target)
        }
    }

    @discardableResult
    func schedulePinSave() -> DispatchWorkItem? {
        pins.enqueue(snapshotPins(from: engine)) { [weak self] revision, saved in
            self?.queue.async { [weak self] in
                guard let self, self.pins.finish(revision, saved: saved) else { return }
                self.publish(immediate: true)
            }
        }
    }
}
