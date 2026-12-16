import Foundation

/// Navigation data is disposable. The session engine never queries the desktop or depends on this cache.
/// The owning StateStore serializes all access on its queue.
struct SessionDestinations {
    struct Request {
        let id: UUID
        let forced: Bool
        let generation: UInt64
        let done: Task<Void, Never>
    }

    struct Entry {
        let token = UUID()
        var host: SessionHost?
        var discovered: JumpTarget?
        var nextCheck = Date.distantPast
        var request: Request?
    }

    let finder: StateStore.DesktopTargetFinder?
    let installed: StateStore.DesktopInstalledChecker?
    var generation: UInt64 = 0
    var entries: [String: Entry] = [:]

    mutating func observe(_ source: SessionChanges.HostUpdate, identity: SessionIdentity) -> Bool {
        let old = entries[identity.key]?.host
        guard !source.preserveExisting || old == nil else { return false }
        let host = SessionHost(source.terminal)?.preservingOwner(from: old)
        guard host != old else { return false }
        entries[identity.key] = Entry(host: host)
        return true
    }

    mutating func restore(_ target: JumpTarget, for key: String) {
        guard entries[key]?.host == nil else { return }
        if let host = SessionHost(target: target) {
            entries[key] = Entry(host: host)
        } else if case .claudeDesktop = target {
            // Older builds persisted a derived desktop ID. Refresh it before use.
            entries[key] = Entry(discovered: target)
        }
    }

    /// A provider's native desktop link is a fallback, not evidence of the user's current host.
    func target(for session: SessionRecord?) -> JumpTarget? {
        guard let session else { return nil }
        let entry = entries[session.key]
        let fallback: JumpTarget?
        switch session.identity.agent {
        case .codex: fallback = session.identity.metadataID.map { .codex(id: $0) }
        case .antigravity: fallback = .antigravityApp
        default: fallback = nil
        }
        let target = entry?.host?.target ?? entry?.discovered ?? fallback
        if let app = target?.kind.desktopApp, installed?(app) == false { return nil }
        return target
    }

    func canDiscover(_ session: SessionRecord) -> Bool {
        finder != nil && session.identity.agent == .claudeCode && session.identity.metadataID != nil
            && entries[session.key]?.host == nil
    }

    func shouldDiscover(_ session: SessionRecord) -> Bool {
        let entry = entries[session.key]
        return canDiscover(session) && entry?.request == nil && (entry?.nextCheck ?? .distantPast) <= Date()
    }
}

extension StateStore {
    public func getJumpTarget(key: String) -> JumpTarget? {
        queue.sync { destinations.target(for: engine.sessions[key]) }
    }

    public func getResumeContext(key: String) -> ResumeSpec? {
        queue.sync { engine.sessions[key]?.resume }
    }

    public func updateJumpTarget(key: String, jump: JumpTarget) {
        queue.sync {
            guard let session = engine.sessions[key],
                  let jump = SessionNavigation.validatePersistedJump(agent: session.identity.agent, target: jump) else { return }
            if case .codex(let id) = jump, id != session.identity.metadataID { return }
            destinations.entries[key] = nil
            destinations.restore(jump, for: key)
            if session.isPinned { schedulePinSave() }
            publish(immediate: true)
        }
    }

    public func refreshMissingDestinations() {
        queue.async { [weak self] in
            guard let self else { return }
            for session in self.engine.sessions.values where self.destinations.shouldDiscover(session) {
                if self.destinations.target(for: session) == nil { self.startLookup(key: session.key, refresh: false) }
            }
        }
    }

    public func refreshAllDestinations() {
        queue.async { [weak self] in
            guard let self else { return }
            self.destinations.generation &+= 1
            self.publish(immediate: true)
            for session in self.engine.sessions.values where self.destinations.canDiscover(session) {
                self.startLookup(key: session.key, refresh: true)
            }
        }
    }

    func startLookup(key: String, refresh: Bool) {
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.resolveSessionDestination(key: key, refresh: refresh)
        }
    }

    public func resolveSessionDestination(key: String, refresh: Bool = false) async -> JumpTarget? {
        while !Task.isCancelled {
            let request: SessionDestinations.Request? = queue.sync {
                guard let session = engine.sessions[key], destinations.canDiscover(session),
                      let finder = destinations.finder, let id = session.identity.metadataID else { return nil }
                var entry = destinations.entries[key] ?? .init()
                if let request = entry.request {
                    onLookupJoined?(key)
                    return request
                }
                guard refresh || Date() >= entry.nextCheck else { return nil }
                let requestID = UUID()
                let agent = session.identity.agent
                let done = Task<Void, Never>.detached(priority: .utility) { [weak self, lookupQueue] in
                    let found = await withCheckedContinuation { continuation in
                        lookupQueue.async {
                            continuation.resume(returning: finder(agent, id, refresh))
                        }
                    }
                    self?.completeLookup(key: key, id: requestID, result: found)
                }
                let request = SessionDestinations.Request(id: requestID, forced: refresh,
                                                          generation: destinations.generation, done: done)
                entry.request = request
                destinations.entries[key] = entry
                return request
            }
            guard let request else { return getJumpTarget(key: key) }
            await request.done.value
            let retry = queue.sync {
                refresh && engine.sessions[key] != nil && (!request.forced || request.generation != destinations.generation)
            }
            if !retry { return getJumpTarget(key: key) }
        }
        return nil
    }

    private func completeLookup(key: String, id: UUID, result: JumpTarget?) {
        queue.sync {
            defer { onLookupCompleted?(key) }
            guard let session = engine.sessions[key], var entry = destinations.entries[key],
                  let request = entry.request, request.id == id else { return }
            let previous = destinations.target(for: session)
            entry.request = nil
            if request.generation == destinations.generation {
                entry.discovered = result
                entry.nextCheck = Date().addingTimeInterval(result == nil ? 5 : 60)
            }
            destinations.entries[key] = entry
            if request.forced || previous != destinations.target(for: session) { publish(immediate: true) }
        }
    }
}

extension SessionRecord {
    var resume: ResumeSpec? {
        guard identity.agent.isResumable, let id = identity.metadataID else { return nil }
        return ResumeSpec(agent: identity.agent, sessionId: id, cwd: cwd)
    }
}

extension StateStore {
    /// Read the last known working directory per provider in a single consistent pass.
    public func recentWorkspaces() -> [AgentId: String] {
        queue.sync {
            var latest: [AgentId: (time: Date, cwd: String)] = [:]
            for key in engine.order {
                guard let row = engine.sessions[key], let cwd = row.resume?.cwd else { continue }
                let date = ISO8601Date.parse(row.lastEventAt) ?? .distantPast
                let agent = row.identity.agent
                if let previous = latest[agent], previous.time >= date { continue }
                latest[agent] = (date, cwd)
            }
            return latest.mapValues(\.cwd)
        }
    }
}
