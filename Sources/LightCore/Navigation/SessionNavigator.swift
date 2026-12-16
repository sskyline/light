import Foundation

/// Captures the host lifetime and alerts at click time. The key alone can be reused after removal.
public struct NavigationRequest: Sendable {
    public let key: String
    public let kind: JumpTargetKind
    let token: UUID
    let approvalIDs: Set<Int>
}

extension StateStore {
    public func navigationRequest(for session: SessionState) -> NavigationRequest? {
        queue.sync {
            guard let current = destinations.target(for: engine.sessions[session.key]),
                  current.kind == session.jumpTarget else { return nil }
            if destinations.entries[session.key] == nil { destinations.entries[session.key] = .init() }
            guard let token = destinations.entries[session.key]?.token else { return nil }
            return NavigationRequest(key: session.key, kind: current.kind, token: token,
                                     approvalIDs: Set((session.unreadApprovals ?? []).compactMap(\.approvalId)))
        }
    }

    public func isCurrent(_ request: NavigationRequest) -> Bool {
        queue.sync { destinations.entries[request.key]?.token == request.token }
    }

    func navigationContext(_ request: NavigationRequest) -> (target: JumpTarget, resume: ResumeSpec?)? {
        queue.sync {
            guard destinations.entries[request.key]?.token == request.token,
                  let row = engine.sessions[request.key], let target = destinations.target(for: row),
                  target.kind == request.kind else { return nil }
            return (target, row.resume)
        }
    }

    func remember(_ target: JumpTarget, for request: NavigationRequest) {
        queue.sync {
            guard let row = engine.sessions[request.key], let host = SessionHost(target: target),
                  target.kind == request.kind, destinations.entries[request.key]?.token == request.token else { return }
            destinations.entries[request.key]?.host = host
            if row.isPinned { schedulePinSave() }
            publish(immediate: true)
        }
    }
}

/// External commands run on a dedicated queue. UI state and panel lifetime stay with the caller.
public struct SessionNavigator: Sendable {
    private let store: StateStore
    private let presence: PresenceWatcher
    private let claudeConfigDir: String
    private let execute: ProcessExec
    private let worker = DispatchQueue(label: "com.light.session-navigation", qos: .userInitiated)

    public init(store: StateStore, presence: PresenceWatcher, configuration: RuntimeConfiguration,
                execute: ProcessExec? = nil) {
        self.store = store
        self.presence = presence
        self.claudeConfigDir = configuration.paths.claudeDir
        self.execute = execute ?? { [environment = configuration.environment] in
            try ProcessRunner.run(executable: $0, args: $1, timeout: $2, environment: environment)
        }
    }

    public func open(_ request: NavigationRequest, allowUnverifiedRestore: Bool = false) async -> OpenSessionResponse {
        _ = await store.resolveSessionDestination(key: request.key, refresh: true)
        guard !Task.isCancelled else { return OpenSessionResponse(opened: false) }
        return await withCheckedContinuation { continuation in
            worker.async {
                continuation.resume(returning: perform(request, allowUnverifiedRestore: allowUnverifiedRestore))
            }
        }
    }

    private func perform(_ request: NavigationRequest, allowUnverifiedRestore: Bool) -> OpenSessionResponse {
        guard let context = store.navigationContext(request) else {
            return OpenSessionResponse(opened: false, message: "会话位置已变化，请重新选择会话。")
        }
        do {
            let result = try SessionNavigation.openOrReopenJumpTarget(
                context.target, resume: context.resume, exec: execute, claudeConfigDir: claudeConfigDir,
                allowUnverifiedRestore: allowUnverifiedRestore,
                onTargetUpdated: { store.remember($0, for: request) }
            )
            return OpenSessionResponse(opened: result.opened, message: result.opened ? nil : "系统未能打开目标。")
        } catch {
            let message = error.localizedDescription
            if let app = request.kind.desktopApp,
               message.localizedCaseInsensitiveContains("Unable to find application") {
                presence.markNotInstalled(app)
            }
            return OpenSessionResponse(opened: false, message: message, canResumeInNewTab: error is RexSessionLocationUnknown)
        }
    }
}
