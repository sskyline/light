import Foundation

public final class StateStore: @unchecked Sendable {
    public enum PersistenceMode: Sendable {
        case readOnly
        case readWrite
    }

    public enum DesktopLookupRefresh: Equatable, Sendable {
        case cached
        case forced
        case batch(UInt64)

        public var isForced: Bool { self != .cached }
        public var batchToken: UInt64? {
            if case .batch(let token) = self { return token }
            return nil
        }
    }

    public typealias DesktopTargetFinder = @Sendable (_ agent: AgentId, _ id: String, _ refresh: DesktopLookupRefresh) -> JumpTarget?
    public typealias DesktopInstalledChecker = @Sendable (_ app: SwitchTarget) -> Bool

    public static let doneLingerSeconds: TimeInterval = 8
    public static let errorLingerSeconds: TimeInterval = 5
    public static let staleWorkingSeconds: TimeInterval = 4 * 60
    public static let staleWaitingSeconds: TimeInterval = 60
    public static let subagentStaleWorkingSeconds: TimeInterval = 4 * 60
    public static let idleGCSeconds: TimeInterval = 60 * 60
    public static let recentCap = 30
    public static let subagentCap = 50
    public static let publishIntervalSeconds: TimeInterval = 0.75

    public struct Timeouts: Sendable {
        public var doneLingerSeconds: TimeInterval
        public var errorLingerSeconds: TimeInterval
        public var staleWorkingSeconds: TimeInterval
        public var staleWaitingSeconds: TimeInterval
        public var subagentStaleWorkingSeconds: TimeInterval
        public var idleGCSeconds: TimeInterval

        public init(
            doneLingerSeconds: TimeInterval = StateStore.doneLingerSeconds,
            errorLingerSeconds: TimeInterval = StateStore.errorLingerSeconds,
            staleWorkingSeconds: TimeInterval = StateStore.staleWorkingSeconds,
            staleWaitingSeconds: TimeInterval = StateStore.staleWaitingSeconds,
            subagentStaleWorkingSeconds: TimeInterval = StateStore.subagentStaleWorkingSeconds,
            idleGCSeconds: TimeInterval = StateStore.idleGCSeconds
        ) {
            self.doneLingerSeconds = doneLingerSeconds
            self.errorLingerSeconds = errorLingerSeconds
            self.staleWorkingSeconds = staleWorkingSeconds
            self.staleWaitingSeconds = staleWaitingSeconds
            self.subagentStaleWorkingSeconds = subagentStaleWorkingSeconds
            self.idleGCSeconds = idleGCSeconds
        }

        public static let `default` = Timeouts()
    }

    private struct DesktopLookupState {
        var target: JumpTarget?
        var nextCheck: Date
        var request: DesktopLookupRequest?
    }

    private struct DesktopLookupRequest {
        let id: UUID
        let forced: Bool
        let generation: UInt64
        let done: Task<Void, Never>
    }

    private struct ChildRoute {
        var rootKey: String
        var subagentId: String
        var name: String?
    }

    private struct StoredSession {
        var state: SessionState
        var mainStatus: AgentStatus
        var mainTurnEnd: TurnEnd?
        var subagents: [String: SubagentState]
        var desktop: DesktopLookupState?
        var jump: JumpTarget?
        var cwd: String?
        var resumeId: String?
        var ended: Bool
    }

    private struct PersistedPinnedSession: Codable {
        var key: String
        var agent: AgentId
        var sessionId: String
        var lastPrompt: String?
        var lastEventAt: String
        var turnEnd: TurnEnd?
        var recent: [LightEvent]?
        var cwd: String?
        var resumeId: String?
        var jump: JumpTarget?
    }

    private struct PersistedFile: Codable {
        var version: Int
        var sessions: [PersistedPinnedSession]
    }

    private let queue = DispatchQueue(label: "com.light.state-store")
    private let lookupQueue = DispatchQueue(label: "com.light.desktop-lookup", attributes: .concurrent)

    private var sessionOrder: [String] = []
    private var sessions: [String: StoredSession] = [:]
    private var childRoutes: [String: ChildRoute] = [:]
    private var ignoredKeys: Set<String> = []
    private var destinationGeneration: UInt64 = 0
    private var approvalSequence: Int = 0
    private var timers: [String: DispatchWorkItem] = [:]
    private var subagentTimers: [String: DispatchWorkItem] = [:]
    private var gcTimers: [String: DispatchWorkItem] = [:]
    private var publishWorkItem: DispatchWorkItem?
    private var lastPublishedAt: Date?
    private var pinnedFilePath: String?

    private let timeouts: Timeouts
    private let findDesktopTarget: DesktopTargetFinder?
    private let isDesktopInstalled: DesktopInstalledChecker?

    public var onStateChanged: (@Sendable (AppStateSnapshot) -> Void)?
    public var onEvent: (@Sendable (LightEvent) -> Void)?
    private let onLookupJoined: (@Sendable (String) -> Void)?
    private let onLookupCompleted: (@Sendable (String) -> Void)?

    public init(
        findDesktopTarget: DesktopTargetFinder? = nil,
        isDesktopInstalled: DesktopInstalledChecker? = nil,
        pinnedFilePath: String? = nil,
        timeouts: Timeouts = .default,
        onLookupJoined: (@Sendable (String) -> Void)? = nil,
        onLookupCompleted: (@Sendable (String) -> Void)? = nil
    ) {
        self.findDesktopTarget = findDesktopTarget
        self.isDesktopInstalled = isDesktopInstalled
        self.pinnedFilePath = pinnedFilePath
        self.timeouts = timeouts
        self.onLookupJoined = onLookupJoined
        self.onLookupCompleted = onLookupCompleted
        if let pinnedFilePath {
            queue.sync {
                self.loadPinnedSessionsLocked(at: pinnedFilePath)
            }
        }
    }

    public func configurePersistence(pinnedFilePath: String, mode: PersistenceMode) {
        queue.sync {
            self.pinnedFilePath = (mode == .readWrite) ? pinnedFilePath : nil
            self.loadPinnedSessionsLocked(at: pinnedFilePath)
        }
    }

    public func suspendPersistence() {
        queue.sync { pinnedFilePath = nil }
    }

    public func getState() -> AppStateSnapshot {
        queue.sync { snapshotLocked() }
    }

    public func getJumpTarget(key: String) -> JumpTarget? {
        queue.sync { effectiveJumpTargetLocked(sessions[key]) }
    }

    public func getResumeContext(key: String) -> ResumeSpec? {
        queue.sync {
            guard let s = sessions[key],
                  s.state.agent.isResumable,
                  let resumeId = s.resumeId,
                  Validation.isSessionUUID(resumeId) else {
                return nil
            }
            return ResumeSpec(agent: s.state.agent, sessionId: resumeId, cwd: s.cwd)
        }
    }

    public func getTitleSession(key: String) -> (agent: AgentId, id: String)? {
        queue.sync { getTitleSessionLocked(key: key) }
    }

    private func getTitleSessionLocked(key: String) -> (agent: AgentId, id: String)? {
        guard let agent = sessions[key]?.state.agent, agent.hasSessionTitles else { return nil }
        let prefix = agent.rawValue + "::"
        guard key.hasPrefix(prefix) else { return nil }
        let id = String(key.dropFirst(prefix.count))
        return Validation.isSessionUUID(id) ? (agent, id) : nil
    }

    public func resolveSessionDestination(key: String, refresh: Bool = false) async -> JumpTarget? {
        await resolveSessionDestination(key: key, refresh: refresh, isBatch: false)
    }

    private func resolveSessionDestination(key: String, refresh: Bool, isBatch: Bool) async -> JumpTarget? {
        guard let finder = findDesktopTarget else {
            return getJumpTarget(key: key)
        }

        while true {
            enum Action {
                case done(JumpTarget?)
                case wait(DesktopLookupRequest)
            }

            let action: Action = queue.sync {
                guard var stored = sessions[key],
                      let titleSession = getTitleSessionLocked(key: key),
                      titleSession.agent != .antigravity,
                      allowsDesktopLookup(stored.jump) else {
                    if refresh, sessions[key]?.state.agent == .antigravity {
                        publishStateLocked(immediate: true)
                    }
                    return .done(effectiveJumpTargetLocked(sessions[key]))
                }
                var lookup = stored.desktop ?? DesktopLookupState(target: nil, nextCheck: .distantPast, request: nil)
                if let request = lookup.request {
                    onLookupJoined?(key)
                    return .wait(request)
                }
                guard refresh || Date() >= lookup.nextCheck else {
                    return .done(effectiveJumpTargetLocked(stored))
                }
                let requestID = UUID()
                let generation = destinationGeneration
                let mode: DesktopLookupRefresh = refresh ? (isBatch ? .batch(generation) : .forced) : .cached
                let done = Task<Void, Never>.detached { [weak self, lookupQueue] in
                    let found: JumpTarget? = await withCheckedContinuation { continuation in
                        lookupQueue.async {
                            continuation.resume(returning: finder(titleSession.agent, titleSession.id, mode))
                        }
                    }
                    self?.completeDesktopLookup(key: key, requestID: requestID, found: found, forced: refresh)
                }
                let request = DesktopLookupRequest(id: requestID, forced: refresh, generation: generation, done: done)
                lookup.request = request
                stored.desktop = lookup
                sessions[key] = stored
                return .wait(request)
            }

            switch action {
            case .done(let target):
                return target
            case .wait(let request):
                await request.done.value
                let shouldRetry: Bool = queue.sync {
                    guard refresh, sessions[key] != nil else { return false }
                    return !request.forced || request.generation < destinationGeneration
                }
                if shouldRetry {
                    continue
                }
                return queue.sync {
                    if refresh {
                        publishStateLocked(immediate: true)
                    }
                    return effectiveJumpTargetLocked(sessions[key])
                }
            }
        }
    }

    private func completeDesktopLookup(key: String, requestID: UUID, found: JumpTarget?, forced: Bool) {
        queue.sync {
            defer { onLookupCompleted?(key) }
            guard var stored = sessions[key] else { return }
            guard allowsDesktopLookup(stored.jump), stored.desktop?.request?.id == requestID else { return }
            let previous = effectiveJumpTargetLocked(stored)
            stored.desktop = DesktopLookupState(
                target: found,
                nextCheck: Date().addingTimeInterval(found != nil ? 60 : 5),
                request: nil
            )
            sessions[key] = stored
            let current = effectiveJumpTargetLocked(stored)
            if previous != current || (forced && stored.jump?.kind == .codex) {
                publishStateLocked(immediate: true)
            }
        }
    }

    @discardableResult
    public func ingest(_ rawEvent: RawIncomingEvent) -> LightEvent {
        let (ingested, lookupKey) = queue.sync { ingestLocked(rawEvent) }
        if let lookupKey {
            Task.detached { [weak self] in
                _ = await self?.resolveSessionDestination(key: lookupKey)
            }
        }
        onEvent?(ingested)
        return ingested
    }

    private func normalizedKey(agent: AgentId, rawSessionId: String?) -> (key: String, suffix: String, titleUUID: String?, shortId: String) {
        let titleUUID: String? = (agent.hasSessionTitles && rawSessionId.map(Validation.isSessionUUID) == true)
            ? rawSessionId!.lowercased()
            : nil
        let suffix = titleUUID ?? ((rawSessionId?.isEmpty == false) ? rawSessionId! : "default")
        let key = "\(agent.rawValue)::\(suffix)"
        let shortId = Validation.shortSessionId(titleUUID ?? rawSessionId)
        return (key, suffix, titleUUID, shortId)
    }

    private func ingestLocked(_ rawEvent: RawIncomingEvent) -> (LightEvent, String?) {
        let rawSessionId = rawEvent.sessionId
        let norm = normalizedKey(agent: rawEvent.agent, rawSessionId: rawSessionId)
        let titleSessionId = norm.titleUUID
        let sessionId = norm.shortId
        let timestamp: String
        if let supplied = rawEvent.timestamp, ISO8601Date.parse(supplied) != nil {
            timestamp = supplied
        } else {
            timestamp = ISO8601Date.nowString()
        }
        let toolCallId: String? = {
            guard let id = rawEvent.toolCallId, !id.isEmpty, id.count <= 256 else { return nil }
            return id
        }()

        var evt = LightEvent(
            agent: rawEvent.agent,
            type: rawEvent.type,
            sessionId: sessionId,
            tool: Validation.truncate(rawEvent.tool, max: 80),
            toolTarget: Validation.truncate(rawEvent.toolTarget, max: 160),
            toolCallId: toolCallId,
            approvalId: nil,
            message: Validation.truncate(rawEvent.message, max: 400),
            timestamp: timestamp
        )

        let key = norm.key
        if ignoredKeys.contains(key) {
            return (evt, nil)
        }

        // Route subagent events (explicit subagentId / subagent_* / parentSessionId / learned childRoutes).
        let explicitSubId = Validation.sanitizeSubagentId(rawEvent.subagentId)
        let explicitSubName = Validation.sanitizeSubagentName(rawEvent.subagentName)
        let explicitParent = rawEvent.parentSessionId.flatMap { raw -> (key: String, suffix: String, titleUUID: String?, shortId: String)? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return normalizedKey(agent: evt.agent, rawSessionId: trimmed)
        }
        let hasDistinctParent = explicitParent != nil && explicitParent!.key != key

        // Route learned child threads first when no explicit subagentId or distinct parentSessionId is given.
        if !hasDistinctParent && explicitSubId == nil, let mapped = childRoutes[key] {
            let rootKey = resolveRootKeyLocked(mapped.rootKey)
            if ignoredKeys.contains(rootKey) { return (evt, nil) }
            let parentNorm = normalizedParent(agent: evt.agent, rootKey: rootKey)
            return ingestSubagentLocked(
                rawEvent: rawEvent,
                evt: evt,
                parentKey: rootKey,
                parentSessionId: parentNorm.shortId,
                parentTitleUUID: parentNorm.titleUUID,
                subagentId: mapped.subagentId,
                subagentName: explicitSubName ?? mapped.name
            )
        }

        if explicitSubId != nil || evt.type == .subagentStart || evt.type == .subagentStop || hasDistinctParent {
            let directParent = explicitParent ?? norm
            let resolvedRootKey = resolveRootKeyLocked(directParent.key)
            // Guard against cyclic parent declarations (e.g. A -> B when B is already a descendant of A).
            let isCycle = hasDistinctParent && resolvedRootKey == key
            if !isCycle {
                let targetParent: (key: String, suffix: String, titleUUID: String?, shortId: String)
                if resolvedRootKey != directParent.key && resolvedRootKey != key {
                    targetParent = normalizedParent(agent: evt.agent, rootKey: resolvedRootKey)
                } else {
                    targetParent = directParent
                }
                if ignoredKeys.contains(targetParent.key) { return (evt, nil) }
                let resolvedSubId = explicitSubId ?? (hasDistinctParent ? norm.suffix : "subagent")
                var adoptedLookupKey: String?
                if hasDistinctParent && targetParent.key != key {
                    if sessions[key] != nil {
                        adoptedLookupKey = adoptSessionAsSubagentLocked(
                            childKey: key,
                            parentSessionId: targetParent.suffix,
                            name: explicitSubName,
                            subagentIdOverride: resolvedSubId
                        )
                    } else {
                        childRoutes[key] = ChildRoute(
                            rootKey: targetParent.key,
                            subagentId: resolvedSubId,
                            name: explicitSubName ?? childRoutes[key]?.name
                        )
                        for (grandKey, var route) in childRoutes where route.rootKey == key {
                            route.rootKey = targetParent.key
                            childRoutes[grandKey] = route
                        }
                    }
                }
                let (ingestedEvt, lookupKey) = ingestSubagentLocked(
                    rawEvent: rawEvent,
                    evt: evt,
                    parentKey: targetParent.key,
                    parentSessionId: targetParent.shortId,
                    parentTitleUUID: targetParent.titleUUID,
                    subagentId: resolvedSubId,
                    subagentName: explicitSubName
                )
                return (ingestedEvt, lookupKey ?? adoptedLookupKey)
            }
        }

        let prev = sessions[key]
        // Codex can report child tools under the parent session after its turn ends.
        // Leave the finished turn and its idle timer intact until the next prompt.
        if evt.agent == .codex, prev?.state.turnEnd != nil,
           prev?.subagents.values.contains(where: \.isRunning) != true,
           [.toolUse, .toolResult, .approvalRequest].contains(evt.type) {
            return (evt, nil)
        }
        let validCwd = Validation.sanitizeCwd(rawEvent.cwd) ?? prev?.cwd
        let resumeId: String? = {
            if evt.agent.isResumable, let rawSessionId, Validation.isSessionUUID(rawSessionId) {
                return rawSessionId.lowercased()
            }
            return prev?.resumeId
        }()

        if evt.type == .sessionEnd {
            cancelTimersLocked(for: key)
            if var existing = prev {
                existing.subagents.removeAll()
                existing.mainStatus = .idle
                existing.mainTurnEnd = nil
                if existing.state.isPinned {
                    existing.state.status = .idle
                    existing.state.currentTool = nil
                    existing.state.startedAt = nil
                    existing.state.subagents = nil
                    existing.cwd = validCwd
                    existing.resumeId = resumeId
                    existing.ended = true
                    if existing.jump == nil && rawEvent.terminalProvided {
                        existing.jump = SessionNavigation.resolveJumpTarget(
                            agent: evt.agent,
                            sessionUUID: titleSessionId,
                            terminal: rawEvent.terminal
                        )
                    }
                    sessions[key] = existing
                    savePinnedSessionsLocked()
                } else if existing.state.unreadApprovals?.isEmpty == false {
                    existing.state.status = .idle
                    existing.state.currentTool = nil
                    existing.state.startedAt = nil
                    existing.state.subagents = nil
                    existing.jump = nil
                    existing.cwd = validCwd
                    existing.resumeId = resumeId
                    existing.ended = true
                    sessions[key] = existing
                } else {
                    removeKeyLocked(key)
                }
            }
            publishStateLocked(immediate: true)
            return (evt, nil)
        }

        let recent = prev?.state.recent ?? []
        let finalDenial = evt.agent == .antigravity &&
            evt.type == .error &&
            rawEvent.autoApprovalFailed &&
            !(recent.first?.type == .autoApprovalFailed && recent.first?.message == evt.message)

        var denial: LightEvent?
        if finalDenial {
            var copy = evt
            copy.type = .autoApprovalFailed
            approvalSequence += 1
            copy.approvalId = approvalSequence
            denial = copy
        } else if evt.type == .autoApprovalFailed {
            approvalSequence += 1
            evt.approvalId = approvalSequence
            denial = evt
        }

        let isInternalPrompt: Bool = {
            guard evt.type == .userPrompt else { return false }
            if rawEvent.isInternalPrompt { return true }
            if evt.agent == .claudeCode, let msg = evt.message?.trimmingCharacters(in: .whitespacesAndNewlines) {
                return msg.hasPrefix("<agent-message") || msg.hasPrefix("<task-notification")
            }
            return false
        }()

        let history = (finalDenial && denial != nil) ? ([denial!] + recent) : recent
        let newRecent: [LightEvent] = (evt.type == .approvalRequest || isInternalPrompt)
            ? recent
            : Array(([evt] + history).prefix(Self.recentCap))

        let unreadApprovals: [LightEvent]? = {
            if let denial {
                return [denial] + (prev?.state.unreadApprovals ?? [])
            }
            if evt.type == .userPrompt && !isInternalPrompt {
                return nil
            }
            return prev?.state.unreadApprovals
        }()

        var subagents = prev?.subagents ?? [:]
        var mainStatus = prev?.mainStatus ?? prev?.state.status ?? .idle
        var mainTurnEnd = prev?.mainTurnEnd ?? prev?.state.turnEnd

        var nextState = SessionState(
            key: key,
            agent: evt.agent,
            sessionId: sessionId,
            status: prev?.state.status ?? .idle,
            pinned: prev?.state.isPinned == true ? true : nil,
            jumpTarget: nil,
            currentTool: prev?.state.currentTool,
            lastPrompt: prev?.state.lastPrompt,
            lastEventAt: evt.timestamp,
            startedAt: prev?.state.startedAt,
            turnEnd: nil,
            unreadApprovals: unreadApprovals,
            subagents: nil,
            recent: newRecent
        )

        switch evt.type {
        case .sessionStart:
            cancelSubagentTimersLocked(for: key)
            subagents.removeAll()
            mainStatus = .idle
            mainTurnEnd = nil
            nextState.status = .idle
            nextState.currentTool = nil
            nextState.startedAt = nil
            nextState.lastPrompt = nil
        case .userPrompt:
            if isInternalPrompt {
                // System subagent hand-back continuation: resume working without overwriting
                // the human's lastPrompt, resetting startedAt, or wiping finished subagents.
                mainStatus = .working
                mainTurnEnd = nil
                nextState.status = .working
                if nextState.startedAt == nil { nextState.startedAt = evt.timestamp }
                nextState.currentTool = nil
            } else {
                // Clear completed subagents from the previous turn; keep still-running background subagents.
                let staleIds = subagents.compactMap { $0.value.isRunning ? nil : $0.key }
                for sid in staleIds {
                    cancelSubagentTimerLocked(parentKey: key, subagentId: sid)
                    subagents.removeValue(forKey: sid)
                }
                mainStatus = .working
                mainTurnEnd = nil
                nextState.status = .working
                nextState.startedAt = evt.timestamp
                nextState.lastPrompt = evt.message
                nextState.currentTool = nil
            }
        case .toolUse:
            mainStatus = .working
            mainTurnEnd = nil
            nextState.status = .working
            nextState.currentTool = evt.tool ?? evt.message
            if nextState.startedAt == nil { nextState.startedAt = evt.timestamp }
        case .approvalRequest:
            mainStatus = .waiting
            mainTurnEnd = nil
            nextState.status = .waiting
            nextState.currentTool = evt.tool ?? evt.message
            if nextState.startedAt == nil { nextState.startedAt = evt.timestamp }
        case .autoApprovalFailed:
            mainStatus = .autoApprovalFailed
            nextState.status = .autoApprovalFailed
            nextState.currentTool = nil
        case .toolResult:
            mainStatus = .working
            mainTurnEnd = nil
            nextState.status = .working
            nextState.currentTool = nil
            if nextState.startedAt == nil { nextState.startedAt = evt.timestamp }
        case .stop:
            mainStatus = .done
            let end = TurnEnd(type: .stop, timestamp: evt.timestamp)
            mainTurnEnd = end
            nextState.currentTool = nil
            if subagents.values.contains(where: \.isRunning) {
                nextState.status = .working
                nextState.turnEnd = nil
                if nextState.startedAt == nil { nextState.startedAt = evt.timestamp }
            } else {
                nextState.status = .done
                nextState.turnEnd = end
            }
        case .interrupt:
            mainStatus = .idle
            let end = TurnEnd(type: .interrupt, timestamp: evt.timestamp)
            mainTurnEnd = end
            for (sid, var sub) in subagents where sub.isRunning {
                cancelSubagentTimerLocked(parentKey: key, subagentId: sid)
                sub.status = .done
                sub.currentTool = nil
                sub.currentAction = nil
                sub.endedAt = evt.timestamp
                sub.lastEventAt = evt.timestamp
                subagents[sid] = sub
            }
            nextState.status = .idle
            nextState.turnEnd = end
            nextState.currentTool = nil
            nextState.startedAt = nil
        case .error:
            mainStatus = .error
            let end = TurnEnd(type: .error, timestamp: evt.timestamp)
            mainTurnEnd = end
            nextState.status = .error
            nextState.turnEnd = end
            nextState.currentTool = nil
        case .notification:
            nextState.turnEnd = prev?.state.turnEnd
        case .sessionEnd, .subagentStart, .subagentStop:
            break
        }

        nextState.subagents = Self.sortedSubagents(subagents)

        let previousJump = (!rawEvent.terminalProvided && evt.type != .sessionStart) ? prev?.jump : nil
        var jump = previousJump ?? SessionNavigation.resolveJumpTarget(
            agent: evt.agent,
            sessionUUID: titleSessionId,
            terminal: rawEvent.terminal
        )

        // A block-only event keeps the last resolved workspace for this same pane.
        if case .rex(nil, let block) = jump,
           case .rex(let owner?, let previousBlock) = prev?.jump, block == previousBlock {
            jump = .rex(session: owner, id: block)
        }

        if sessions[key] == nil {
            sessionOrder.append(key)
        }
        sessions[key] = StoredSession(
            state: nextState,
            mainStatus: mainStatus,
            mainTurnEnd: mainTurnEnd,
            subagents: subagents,
            desktop: allowsDesktopLookup(jump) ? prev?.desktop : nil,
            jump: jump,
            cwd: validCwd,
            resumeId: resumeId,
            ended: false
        )

        let shouldSavePinned = nextState.isPinned && (
            evt.type == .sessionStart ||
            evt.type == .userPrompt ||
            evt.type == .stop ||
            evt.type == .interrupt ||
            evt.type == .error ||
            prev?.cwd != validCwd ||
            prev?.resumeId != resumeId ||
            prev?.jump != jump
        )
        if shouldSavePinned {
            savePinnedSessionsLocked()
        }

        scheduleAutoResetLocked(for: key)
        scheduleGcLocked(for: key)

        let immediate = (
            evt.type == .approvalRequest ||
            evt.type == .autoApprovalFailed ||
            evt.type == .error ||
            evt.type == .stop ||
            evt.type == .interrupt ||
            evt.type == .userPrompt
        )
        publishStateLocked(immediate: immediate)
        let lookup = sessions[key]?.desktop
        let needsLookup = findDesktopTarget != nil && allowsDesktopLookup(jump) && titleSessionId != nil
            && evt.agent != .antigravity && lookup?.request == nil
            && (lookup?.nextCheck ?? .distantPast) <= Date()
        return (evt, needsLookup ? key : nil)
    }

    private func ingestSubagentLocked(
        rawEvent: RawIncomingEvent,
        evt: LightEvent,
        parentKey: String,
        parentSessionId: String,
        parentTitleUUID: String?,
        subagentId: String,
        subagentName: String?
    ) -> (LightEvent, String?) {
        let timestamp = evt.timestamp
        if evt.type == .sessionStart {
            return (evt, nil)
        }

        var parentCreated = false
        var stored: StoredSession
        if let existing = sessions[parentKey] {
            stored = existing
        } else {
            parentCreated = true
            let validCwd = Validation.sanitizeCwd(rawEvent.cwd)
            let resumeId: String? = (evt.agent.isResumable && parentTitleUUID != nil) ? parentTitleUUID : nil
            let jump = SessionNavigation.resolveJumpTarget(
                agent: evt.agent,
                sessionUUID: parentTitleUUID,
                terminal: rawEvent.terminal
            )
            let shell = SessionState(
                key: parentKey,
                agent: evt.agent,
                sessionId: parentSessionId,
                status: .idle,
                lastEventAt: timestamp,
                startedAt: nil,
                recent: []
            )
            stored = StoredSession(
                state: shell,
                mainStatus: .idle,
                mainTurnEnd: nil,
                subagents: [:],
                desktop: nil,
                jump: jump,
                cwd: validCwd,
                resumeId: resumeId,
                ended: false
            )
        }

        let existingSub = stored.subagents[subagentId]
        // Ignore notifications that would otherwise conjure a phantom .working subagent,
        // and ignore out-of-order late tool_result arriving right after a subagent stops or fails.
        if evt.type == .notification, existingSub == nil || existingSub?.isRunning != true {
            return (evt, nil)
        }
        if let existingSub, !existingSub.isRunning, evt.type == .toolResult {
            let endedRef = existingSub.endedAt ?? existingSub.lastEventAt
            if let ended = ISO8601Date.parse(endedRef),
               let incoming = ISO8601Date.parse(timestamp),
               incoming.timeIntervalSince(ended) <= 2.0 {
                return (evt, nil)
            }
        }

        let resolvedName = subagentName ?? existingSub?.name
        var sub = existingSub ?? SubagentState(
            id: subagentId,
            name: resolvedName,
            status: .working,
            startedAt: timestamp,
            lastEventAt: timestamp
        )
        if let resolvedName { sub.name = resolvedName }
        sub.lastEventAt = timestamp

        var alertStatus: AgentStatus?
        var immediate = false

        switch evt.type {
        case .subagentStart, .userPrompt:
            if existingSub == nil || existingSub?.endedAt != nil {
                sub.startedAt = timestamp
            }
            sub.status = .working
            sub.currentTool = nil
            sub.currentAction = nil
            sub.message = nil
            sub.endedAt = nil
            immediate = true
        case .toolUse:
            sub.status = .working
            sub.endedAt = nil
            sub.currentTool = evt.tool ?? evt.message
            sub.currentAction = ToolActivity.knownAction(tool: evt.tool, message: evt.message, toolTarget: evt.toolTarget)
                ?? ToolActivity.toolActivityLabel(evt)
        case .approvalRequest:
            sub.status = .waiting
            sub.endedAt = nil
            sub.currentTool = evt.tool ?? evt.message
            sub.currentAction = ToolActivity.knownAction(tool: evt.tool, message: evt.message, toolTarget: evt.toolTarget)
                ?? ToolActivity.toolActivityLabel(evt)
            immediate = true
        case .toolResult:
            sub.status = .working
            sub.endedAt = nil
            sub.currentTool = nil
            sub.currentAction = nil
        case .subagentStop, .stop, .interrupt, .sessionEnd:
            // Preserve failure status if the subagent already ended in error or autoApprovalFailed.
            if !sub.isFailure {
                sub.status = .done
            }
            sub.currentTool = nil
            sub.currentAction = nil
            if sub.endedAt == nil { sub.endedAt = timestamp }
            immediate = true
        case .autoApprovalFailed:
            sub.status = .autoApprovalFailed
            sub.currentTool = nil
            sub.currentAction = nil
            sub.message = evt.message
            sub.endedAt = timestamp
            alertStatus = .autoApprovalFailed
            immediate = true

            approvalSequence += 1
            let prefixed = Self.prefixedSubagentMessage(name: sub.name, message: evt.message, fallback: "子代理自动审批失败")
            let denial = LightEvent(
                agent: evt.agent,
                type: .autoApprovalFailed,
                sessionId: stored.state.sessionId,
                tool: evt.tool,
                toolTarget: evt.toolTarget,
                toolCallId: evt.toolCallId,
                approvalId: approvalSequence,
                message: prefixed,
                timestamp: timestamp
            )
            stored.state.unreadApprovals = [denial] + (stored.state.unreadApprovals ?? [])
            stored.state.recent = Array(([denial] + stored.state.recent).prefix(Self.recentCap))
        case .error:
            sub.status = .error
            sub.currentTool = nil
            sub.currentAction = nil
            sub.message = evt.message
            sub.endedAt = timestamp
            alertStatus = .error
            immediate = true

            let prefixed = Self.prefixedSubagentMessage(name: sub.name, message: evt.message, fallback: "子代理执行出错")
            let errEvt = LightEvent(
                agent: evt.agent,
                type: .error,
                sessionId: stored.state.sessionId,
                tool: evt.tool,
                toolTarget: evt.toolTarget,
                toolCallId: evt.toolCallId,
                message: prefixed,
                timestamp: timestamp
            )
            stored.state.recent = Array(([errEvt] + stored.state.recent).prefix(Self.recentCap))
        case .notification, .sessionStart:
            break
        }

        stored.subagents[subagentId] = sub
        pruneSubagentsLocked(&stored, parentKey: parentKey)
        stored.state.subagents = Self.sortedSubagents(stored.subagents)
        if sessions[parentKey] == nil && !sessionOrder.contains(parentKey) {
            sessionOrder.append(parentKey)
        }
        sessions[parentKey] = stored

        if sub.isRunning {
            scheduleSubagentWatchdogLocked(parentKey: parentKey, subagentId: subagentId, status: sub.status)
        } else {
            cancelSubagentTimerLocked(parentKey: parentKey, subagentId: subagentId)
        }

        recomputeEffectiveStateLocked(for: parentKey, timestamp: timestamp, alertStatus: alertStatus)
        scheduleGcLocked(for: parentKey)
        publishStateLocked(immediate: immediate || parentCreated)

        let needsLookup = parentCreated && findDesktopTarget != nil && allowsDesktopLookup(stored.jump) && parentTitleUUID != nil && evt.agent != .antigravity
        return (evt, needsLookup ? parentKey : nil)
    }

    public func adoptSessionAsSubagent(childKey: String, parentSessionId: String, name: String?) {
        let lookupKey: String? = queue.sync {
            adoptSessionAsSubagentLocked(childKey: childKey, parentSessionId: parentSessionId, name: name)
        }
        if let lookupKey {
            Task.detached { [weak self] in
                _ = await self?.resolveSessionDestination(key: lookupKey)
            }
        }
    }

    private func adoptSessionAsSubagentLocked(
        childKey: String,
        parentSessionId: String,
        name: String?,
        subagentIdOverride: String? = nil
    ) -> String? {
        guard let sepRange = childKey.range(of: "::") else { return nil }
        let agentStr = String(childKey[..<sepRange.lowerBound])
        let childSuffix = String(childKey[sepRange.upperBound...])
        guard let agent = AgentId(rawValue: agentStr), !childSuffix.isEmpty else { return nil }

        let directParentNorm = normalizedKey(agent: agent, rawSessionId: parentSessionId)
        let resolvedRootKey = resolveRootKeyLocked(directParentNorm.key)
        let parentNorm = (resolvedRootKey == directParentNorm.key)
            ? directParentNorm
            : normalizedParent(agent: agent, rootKey: resolvedRootKey)
        let parentKey = parentNorm.key
        guard childKey != parentKey, !ignoredKeys.contains(parentKey) else { return nil }

        let resolvedSubId = subagentIdOverride ?? childSuffix
        let sanitizedName = Validation.sanitizeSubagentName(name)
        childRoutes[childKey] = ChildRoute(rootKey: parentKey, subagentId: resolvedSubId, name: sanitizedName ?? childRoutes[childKey]?.name)
        // Re-point any grandchild routes that previously targeted this child.
        for (grandKey, var route) in childRoutes where route.rootKey == childKey {
            route.rootKey = parentKey
            childRoutes[grandKey] = route
        }

        guard let childStored = sessions[childKey] else { return nil }

        cancelTimersLocked(for: childKey)
        sessions.removeValue(forKey: childKey)
        sessionOrder.removeAll { $0 == childKey }

        var parentCreated = false
        var parent: StoredSession
        if let existing = sessions[parentKey] {
            parent = existing
        } else {
            parentCreated = true
            let resumeId: String? = (agent.isResumable && parentNorm.titleUUID != nil) ? parentNorm.titleUUID : nil
            let shell = SessionState(
                key: parentKey,
                agent: agent,
                sessionId: parentNorm.shortId,
                status: .idle,
                lastEventAt: childStored.state.lastEventAt,
                startedAt: childStored.state.startedAt,
                recent: []
            )
            parent = StoredSession(
                state: shell,
                mainStatus: .idle,
                mainTurnEnd: nil,
                subagents: [:],
                desktop: nil,
                jump: nil,
                cwd: childStored.cwd,
                resumeId: resumeId,
                ended: false
            )
            if !sessionOrder.contains(parentKey) {
                sessionOrder.append(parentKey)
            }
        }

        // Convert the child session into a SubagentState under parent.
        let childStatus: AgentStatus = (childStored.state.status == .idle) ? .done : childStored.state.status
        let endedAt: String? = childStatus == .working || childStatus == .waiting
            ? nil
            : (childStored.state.turnEnd?.timestamp ?? childStored.state.lastEventAt)
        let lastFailureMsg = childStored.state.recent.first(where: { $0.type == .error || $0.type == .autoApprovalFailed })?.message
        let sub = SubagentState(
            id: resolvedSubId,
            name: sanitizedName ?? Validation.sanitizeSubagentName(childStored.state.lastPrompt),
            status: childStatus,
            currentTool: childStatus == .working || childStatus == .waiting ? childStored.state.currentTool : nil,
            currentAction: childStatus == .working || childStatus == .waiting ? ToolActivity.currentToolAction(childStored.state) : nil,
            message: (childStatus == .error || childStatus == .autoApprovalFailed) ? lastFailureMsg : nil,
            startedAt: childStored.state.startedAt ?? childStored.state.lastEventAt,
            lastEventAt: childStored.state.lastEventAt,
            endedAt: endedAt
        )
        parent.subagents[resolvedSubId] = sub
        if !sub.isRunning {
            cancelSubagentTimerLocked(parentKey: parentKey, subagentId: resolvedSubId)
        }

        // Flatten any nested subagents that were already under the child.
        for (grandId, grandSub) in childStored.subagents where grandId != resolvedSubId {
            parent.subagents[grandId] = grandSub
            if grandSub.isRunning {
                scheduleSubagentWatchdogLocked(parentKey: parentKey, subagentId: grandId, status: grandSub.status)
            } else {
                cancelSubagentTimerLocked(parentKey: parentKey, subagentId: grandId)
            }
        }

        // Transfer unread approvals from the child to the parent.
        var alertStatus: AgentStatus?
        if let childUnread = childStored.state.unreadApprovals, !childUnread.isEmpty {
            let transferred = childUnread.map { item -> LightEvent in
                var copy = item
                copy.sessionId = parent.state.sessionId
                copy.message = Self.prefixedSubagentMessage(name: sub.name, message: item.message, fallback: "子代理自动审批失败")
                return copy
            }
            parent.state.unreadApprovals = transferred + (parent.state.unreadApprovals ?? [])
            parent.state.recent = Array((transferred + parent.state.recent).prefix(Self.recentCap))
            alertStatus = .autoApprovalFailed
        } else if childStatus == .error {
            let errEvt = LightEvent(
                agent: agent,
                type: .error,
                sessionId: parent.state.sessionId,
                message: Self.prefixedSubagentMessage(name: sub.name, message: lastFailureMsg, fallback: "子代理执行出错"),
                timestamp: childStored.state.lastEventAt
            )
            parent.state.recent = Array(([errEvt] + parent.state.recent).prefix(Self.recentCap))
            alertStatus = .error
        }

        pruneSubagentsLocked(&parent, parentKey: parentKey)
        parent.state.subagents = Self.sortedSubagents(parent.subagents)
        sessions[parentKey] = parent

        if let currentSub = parent.subagents[resolvedSubId], currentSub.isRunning {
            scheduleSubagentWatchdogLocked(parentKey: parentKey, subagentId: resolvedSubId, status: currentSub.status)
        }
        recomputeEffectiveStateLocked(for: parentKey, timestamp: childStored.state.lastEventAt, alertStatus: alertStatus)
        scheduleGcLocked(for: parentKey)
        if childStored.state.isPinned || parent.state.isPinned {
            savePinnedSessionsLocked()
        }
        publishStateLocked(immediate: true)

        let needsLookup = parentCreated && findDesktopTarget != nil && allowsDesktopLookup(parent.jump) && parentNorm.titleUUID != nil && agent != .antigravity
        return needsLookup ? parentKey : nil
    }

    public func ignoreSession(key: String) {
        queue.sync {
            ignoredKeys.insert(key)
            if sessions[key] != nil {
                cancelTimersLocked(for: key)
                removeKeyLocked(key)
                publishStateLocked(immediate: true)
            }
        }
    }

    public func recordCodexDenial(thread: String, reason: String?) {
        let key = "codex::\(thread.lowercased())"
        enum Action {
            case none
            case ingestMain
            case ingestSubagent(parentSessionId: String, subagentId: String, name: String?)
        }
        let action: Action = queue.sync {
            if let mapped = childRoutes[key] {
                let rootKey = resolveRootKeyLocked(mapped.rootKey)
                let parentNorm = normalizedParent(agent: .codex, rootKey: rootKey)
                return .ingestSubagent(parentSessionId: parentNorm.suffix, subagentId: mapped.subagentId, name: mapped.name)
            }
            guard var stored = sessions[key] else { return .none }
            if stored.state.status == .idle || stored.state.turnEnd != nil {
                approvalSequence += 1
                let ts = stored.state.turnEnd?.timestamp ?? stored.state.lastEventAt
                let event = LightEvent(
                    agent: .codex,
                    type: .autoApprovalFailed,
                    sessionId: stored.state.sessionId,
                    approvalId: approvalSequence,
                    message: Validation.truncate(reason, max: 400),
                    timestamp: ts
                )
                stored.state.unreadApprovals = [event] + (stored.state.unreadApprovals ?? [])
                if let endType = stored.state.turnEnd?.type,
                   let idx = stored.state.recent.firstIndex(where: { $0.type.rawValue == endType.rawValue && $0.timestamp == ts }) {
                    stored.state.recent.insert(event, at: idx + 1)
                } else {
                    stored.state.recent.insert(event, at: 0)
                }
                stored.state.recent = Array(stored.state.recent.prefix(Self.recentCap))
                sessions[key] = stored
                if stored.state.isPinned { savePinnedSessionsLocked() }
                publishStateLocked(immediate: true)
                return .none
            }
            return .ingestMain
        }

        switch action {
        case .none:
            break
        case .ingestMain:
            _ = ingest(RawIncomingEvent(
                agent: .codex,
                type: .autoApprovalFailed,
                sessionId: thread,
                message: Validation.truncate(reason, max: 400)
            ))
        case .ingestSubagent(let parentSessionId, let subagentId, let name):
            _ = ingest(RawIncomingEvent(
                agent: .codex,
                type: .autoApprovalFailed,
                sessionId: thread,
                parentSessionId: parentSessionId,
                subagentId: subagentId,
                subagentName: name,
                message: Validation.truncate(reason, max: 400)
            ))
        }
    }

    public func acknowledgeApproval(key: String, id: Int) {
        queue.sync {
            guard var stored = sessions[key],
                  let pending = stored.state.unreadApprovals,
                  pending.contains(where: { $0.approvalId == id }) else {
                return
            }
            let remaining = pending.filter { $0.approvalId != id }
            if remaining.isEmpty {
                stored.state.unreadApprovals = nil
                sessions[key] = stored
                if gcTimers[key] == nil {
                    scheduleGcLocked(for: key)
                }
            } else {
                stored.state.unreadApprovals = remaining
                sessions[key] = stored
            }
            publishStateLocked(immediate: true)
        }
    }

    public func acknowledgeAllApprovals(key: String) {
        queue.sync {
            guard var stored = sessions[key],
                  stored.state.unreadApprovals?.isEmpty == false else {
                return
            }
            stored.state.unreadApprovals = nil
            sessions[key] = stored
            if gcTimers[key] == nil {
                scheduleGcLocked(for: key)
            }
            publishStateLocked(immediate: true)
        }
    }

    @discardableResult
    public func setPinned(key: String, pinned: Bool) -> Bool {
        queue.sync {
            guard var stored = sessions[key] else { return false }
            if pinned {
                stored.state.pinned = true
                gcTimers[key]?.cancel()
                gcTimers.removeValue(forKey: key)
            } else {
                stored.state.pinned = nil
            }
            sessions[key] = stored
            if !pinned {
                scheduleGcLocked(for: key)
            }
            savePinnedSessionsLocked()
            publishStateLocked(immediate: true)
            return true
        }
    }

    public func updateJumpTarget(key: String, jump: JumpTarget) {
        queue.sync {
            guard var stored = sessions[key] else { return }
            stored.jump = jump
            stored.desktop = nil
            stored.ended = false
            sessions[key] = stored
            if stored.state.isPinned { savePinnedSessionsLocked() }
            publishStateLocked(immediate: true)
        }
    }

    public func clearEvents() {
        queue.sync {
            var anyPinned = false
            for key in sessionOrder {
                guard var stored = sessions[key] else { continue }
                stored.state.unreadApprovals = nil
                stored.state.recent = []
                // Clear completed and failed subagents while preserving running subagents.
                let finishedIds = stored.subagents.compactMap { $0.value.isRunning ? nil : $0.key }
                for sid in finishedIds {
                    cancelSubagentTimerLocked(parentKey: key, subagentId: sid)
                    stored.subagents.removeValue(forKey: sid)
                }
                stored.state.subagents = Self.sortedSubagents(stored.subagents)
                if stored.state.isPinned { anyPinned = true }
                sessions[key] = stored
                if gcTimers[key] == nil {
                    scheduleGcLocked(for: key)
                }
            }
            if anyPinned { savePinnedSessionsLocked() }
            publishStateLocked(immediate: true)
        }
    }

    public func removeSession(key: String) {
        queue.sync {
            cancelTimersLocked(for: key)
            guard let existing = sessions[key] else { return }
            removeKeyLocked(key)
            if existing.state.isPinned { savePinnedSessionsLocked() }
            publishStateLocked(immediate: true)
        }
    }

    public func clearAll() {
        queue.sync {
            for t in timers.values { t.cancel() }
            for st in subagentTimers.values { st.cancel() }
            for g in gcTimers.values { g.cancel() }
            timers.removeAll()
            subagentTimers.removeAll()
            gcTimers.removeAll()
            sessions.removeAll()
            sessionOrder.removeAll()
            childRoutes.removeAll()
            ignoredKeys.removeAll()
            publishStateLocked(immediate: true)
        }
    }

    public func refreshAllDestinations() {
        let keys: [String] = queue.sync {
            destinationGeneration &+= 1
            publishStateLocked(immediate: true)
            return sessionOrder
        }
        for key in keys {
            Task.detached { [weak self] in
                _ = await self?.resolveSessionDestination(key: key, refresh: true, isBatch: true)
            }
        }
    }

    private func resolveRootKeyLocked(_ key: String) -> String {
        var current = key
        var visited: Set<String> = [current]
        while let route = childRoutes[current] {
            guard visited.insert(route.rootKey).inserted else { break }
            current = route.rootKey
        }
        return current
    }

    private func normalizedParent(agent: AgentId, rootKey: String) -> (key: String, suffix: String, titleUUID: String?, shortId: String) {
        let prefix = agent.rawValue + "::"
        let suffix = rootKey.hasPrefix(prefix) ? String(rootKey.dropFirst(prefix.count)) : rootKey
        return normalizedKey(agent: agent, rawSessionId: suffix)
    }

    private func removeKeyLocked(_ key: String) {
        sessions.removeValue(forKey: key)
        sessionOrder.removeAll { $0 == key }
        childRoutes = childRoutes.filter { $0.key != key && $0.value.rootKey != key }
    }

    private func subagentTimerKey(_ parentKey: String, _ subagentId: String) -> String {
        "\(parentKey)\u{0}\(subagentId)"
    }

    private func cancelSubagentTimerLocked(parentKey: String, subagentId: String) {
        let tk = subagentTimerKey(parentKey, subagentId)
        subagentTimers[tk]?.cancel()
        subagentTimers.removeValue(forKey: tk)
    }

    private func cancelSubagentTimersLocked(for parentKey: String) {
        let prefix = "\(parentKey)\u{0}"
        let keys = subagentTimers.keys.filter { $0.hasPrefix(prefix) }
        for tk in keys {
            subagentTimers[tk]?.cancel()
            subagentTimers.removeValue(forKey: tk)
        }
    }

    private func cancelTimersLocked(for key: String) {
        timers[key]?.cancel()
        timers.removeValue(forKey: key)
        cancelSubagentTimersLocked(for: key)
        gcTimers[key]?.cancel()
        gcTimers.removeValue(forKey: key)
    }

    private static func sortedSubagents(_ map: [String: SubagentState]) -> [SubagentState]? {
        guard !map.isEmpty else { return nil }
        func rank(_ status: AgentStatus) -> Int {
            switch status {
            case .error: return 0
            case .autoApprovalFailed: return 1
            case .working, .waiting: return 2
            case .done, .idle: return 3
            }
        }
        return map.values.sorted { a, b in
            let ra = rank(a.status), rb = rank(b.status)
            if ra != rb { return ra < rb }
            let ta = ISO8601Date.parse(a.lastEventAt) ?? .distantPast
            let tb = ISO8601Date.parse(b.lastEventAt) ?? .distantPast
            if ta != tb { return ta > tb }
            return a.id < b.id
        }
    }

    private static func prefixedSubagentMessage(name: String?, message: String?, fallback: String) -> String {
        let body = (message?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        if let name, !name.isEmpty {
            return Validation.truncate("[\(name)] \(body)", max: 400) ?? body
        }
        return Validation.truncate(body, max: 400) ?? body
    }

    private func pruneSubagentsLocked(_ stored: inout StoredSession, parentKey: String) {
        guard stored.subagents.count > Self.subagentCap else { return }
        let completed = stored.subagents.values
            .filter { !$0.isRunning && !$0.isFailure }
            .sorted {
                let ta = ISO8601Date.parse($0.endedAt ?? $0.lastEventAt) ?? .distantPast
                let tb = ISO8601Date.parse($1.endedAt ?? $1.lastEventAt) ?? .distantPast
                return ta < tb
            }
        var overflow = stored.subagents.count - Self.subagentCap
        for item in completed where overflow > 0 {
            cancelSubagentTimerLocked(parentKey: parentKey, subagentId: item.id)
            stored.subagents.removeValue(forKey: item.id)
            overflow -= 1
        }
    }

    private func scheduleSubagentWatchdogLocked(parentKey: String, subagentId: String, status: AgentStatus) {
        let tk = subagentTimerKey(parentKey, subagentId)
        subagentTimers[tk]?.cancel()
        subagentTimers.removeValue(forKey: tk)

        let delay: TimeInterval
        switch status {
        case .working: delay = timeouts.subagentStaleWorkingSeconds
        case .waiting: delay = timeouts.staleWaitingSeconds
        default: return
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.subagentTimers.removeValue(forKey: tk)
            guard var stored = self.sessions[parentKey], var sub = stored.subagents[subagentId] else { return }
            guard sub.isRunning else { return }
            let now = ISO8601Date.nowString()
            sub.status = .done
            sub.currentTool = nil
            sub.currentAction = nil
            sub.endedAt = now
            sub.lastEventAt = now
            stored.subagents[subagentId] = sub
            stored.state.subagents = Self.sortedSubagents(stored.subagents)
            self.sessions[parentKey] = stored
            self.recomputeEffectiveStateLocked(for: parentKey, timestamp: now, alertStatus: nil)
            self.publishStateLocked(immediate: true)
        }
        subagentTimers[tk] = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func recomputeEffectiveStateLocked(for key: String, timestamp: String, alertStatus: AgentStatus?) {
        guard var stored = sessions[key] else { return }
        let hasRunning = stored.subagents.values.contains(where: \.isRunning)
        let mainRunning = stored.mainStatus == .working || stored.mainStatus == .waiting

        if let alertStatus {
            stored.state.status = alertStatus
            stored.state.lastEventAt = timestamp
            if alertStatus == .error && !hasRunning && !mainRunning {
                stored.state.turnEnd = TurnEnd(type: .error, timestamp: timestamp)
            }
            sessions[key] = stored
            scheduleAutoResetLocked(for: key)
            return
        }

        if stored.state.status == .error || stored.state.status == .autoApprovalFailed {
            // Preserve the alert while its linger timer is active; record turnEnd if all work finished.
            if !mainRunning && !hasRunning && stored.state.turnEnd == nil {
                stored.state.turnEnd = TurnEnd(type: stored.state.status == .error ? .error : .stop, timestamp: timestamp)
            }
            stored.state.lastEventAt = timestamp
            sessions[key] = stored
            return
        }

        if mainRunning || hasRunning {
            let hasWaitingSub = stored.subagents.values.contains { $0.status == .waiting }
            stored.state.status = (stored.mainStatus == .waiting || hasWaitingSub) ? .waiting : .working
            stored.state.turnEnd = nil
            if stored.state.startedAt == nil {
                stored.state.startedAt = timestamp
            }
            stored.state.lastEventAt = timestamp
            sessions[key] = stored
            scheduleAutoResetLocked(for: key)
        } else if stored.state.status == .working || stored.state.status == .waiting {
            stored.state.status = .done
            stored.state.turnEnd = TurnEnd(type: .stop, timestamp: timestamp)
            stored.state.currentTool = nil
            stored.state.lastEventAt = timestamp
            sessions[key] = stored
            scheduleAutoResetLocked(for: key)
        } else {
            stored.state.lastEventAt = timestamp
            sessions[key] = stored
        }
    }

    private func allowsDesktopLookup(_ jump: JumpTarget?) -> Bool {
        jump == nil || jump?.kind == .codex
    }

    private func effectiveJumpTargetLocked(_ stored: StoredSession?) -> JumpTarget? {
        guard let stored else { return nil }
        if allowsDesktopLookup(stored.jump),
           let paseo = stored.desktop?.target, paseo.kind == .paseo,
           isDesktopInstalled?(.paseo) != false {
            return paseo
        }
        let fallback: JumpTarget? = stored.state.agent == .antigravity ? .antigravityApp : nil
        let target = stored.jump ?? stored.desktop?.target ?? fallback
        if let app = target?.kind.desktopApp, isDesktopInstalled?(app) == false { return nil }
        return target
    }

    private func snapshotLocked() -> AppStateSnapshot {
        let ordered = sessionOrder.compactMap { sessions[$0] }
        let sorted = ordered.enumerated().sorted { lhs, rhs in
            let p1 = lhs.element.state.status.priority
            let p2 = rhs.element.state.status.priority
            if p1 != p2 { return p1 < p2 }
            return lhs.offset < rhs.offset
        }.map { pair -> SessionState in
            var copy = pair.element.state
            copy.jumpTarget = effectiveJumpTargetLocked(pair.element)?.kind
            copy.subagents = Self.sortedSubagents(pair.element.subagents)
            return copy
        }
        return AppStateSnapshot(sessions: sorted)
    }

    private func publishStateLocked(immediate: Bool) {
        let now = Date()
        let remaining: TimeInterval
        if let last = lastPublishedAt {
            remaining = Self.publishIntervalSeconds - now.timeIntervalSince(last)
        } else {
            remaining = 0
        }

        if immediate || remaining <= 0 {
            publishWorkItem?.cancel()
            publishWorkItem = nil
            lastPublishedAt = now
            let snapshot = snapshotLocked()
            let callback = onStateChanged
            DispatchQueue.main.async {
                callback?(snapshot)
            }
        } else if publishWorkItem == nil {
            let item = DispatchWorkItem { [weak self] in
                self?.publishStateLocked(immediate: true)
            }
            publishWorkItem = item
            queue.asyncAfter(deadline: .now() + remaining, execute: item)
        }
    }

    private func scheduleAutoResetLocked(for key: String) {
        timers[key]?.cancel()
        timers.removeValue(forKey: key)
        guard let cur = sessions[key] else { return }

        let delay: TimeInterval
        switch cur.state.status {
        case .done: delay = timeouts.doneLingerSeconds
        case .error: delay = timeouts.errorLingerSeconds
        case .working: delay = timeouts.staleWorkingSeconds
        case .waiting, .autoApprovalFailed: delay = timeouts.staleWaitingSeconds
        case .idle: return
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.timers.removeValue(forKey: key)
            guard var stored = self.sessions[key] else { return }
            let previousStatus = stored.state.status
            guard previousStatus != .idle else { return }

            let hasRunningSubagents = stored.subagents.values.contains(where: \.isRunning)
            let mainRunning = stored.mainStatus == .working || stored.mainStatus == .waiting

            if (previousStatus == .error || previousStatus == .autoApprovalFailed) && (mainRunning || hasRunningSubagents) {
                let hasWaitingSub = stored.subagents.values.contains { $0.status == .waiting }
                stored.state.status = (stored.mainStatus == .waiting || hasWaitingSub) ? .waiting : .working
                stored.state.turnEnd = nil
                self.sessions[key] = stored
                self.scheduleAutoResetLocked(for: key)
                self.publishStateLocked(immediate: true)
                return
            }

            if previousStatus == .waiting && hasRunningSubagents {
                // Only expire the main session's stale .waiting state; do not kill healthy running subagents
                // (each subagent has its own independent watchdog).
                if stored.mainStatus == .waiting {
                    stored.mainStatus = .idle
                }
                let hasWaitingSub = stored.subagents.values.contains { $0.status == .waiting }
                stored.state.status = hasWaitingSub ? .waiting : .working
                stored.state.currentTool = nil
                self.sessions[key] = stored
                self.scheduleAutoResetLocked(for: key)
                self.publishStateLocked(immediate: true)
                return
            }

            if previousStatus == .working || previousStatus == .waiting {
                let now = ISO8601Date.nowString()
                for (sid, var sub) in stored.subagents where sub.isRunning {
                    self.cancelSubagentTimerLocked(parentKey: key, subagentId: sid)
                    sub.status = .done
                    sub.currentTool = nil
                    sub.currentAction = nil
                    sub.endedAt = now
                    stored.subagents[sid] = sub
                }
                stored.state.subagents = Self.sortedSubagents(stored.subagents)
            }

            stored.mainStatus = .idle
            stored.state.status = .idle
            stored.state.startedAt = nil
            stored.state.currentTool = nil
            self.sessions[key] = stored
            if stored.state.isPinned { self.savePinnedSessionsLocked() }
            self.publishStateLocked(immediate: true)
        }
        timers[key] = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleGcLocked(for key: String) {
        gcTimers[key]?.cancel()
        gcTimers.removeValue(forKey: key)
        guard let cur = sessions[key], !cur.state.isPinned else { return }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.gcTimers.removeValue(forKey: key)
            guard let stored = self.sessions[key] else { return }
            if stored.state.status == .idle && !stored.state.isPinned && (stored.state.unreadApprovals?.isEmpty ?? true) {
                self.cancelSubagentTimersLocked(for: key)
                self.removeKeyLocked(key)
                self.timers[key]?.cancel()
                self.timers.removeValue(forKey: key)
                self.publishStateLocked(immediate: true)
            }
        }
        gcTimers[key] = item
        queue.asyncAfter(deadline: .now() + timeouts.idleGCSeconds, execute: item)
    }

    private static func decodePinnedSession(_ item: Any, fallbackDate: Date) -> StoredSession? {
        guard let raw = item as? [String: Any],
              let agentStr = raw["agent"] as? String,
              let agent = AgentId(rawValue: agentStr),
              let key = raw["key"] as? String,
              key.hasPrefix("\(agent.rawValue)::") else {
            return nil
        }
        let keySuffix = String(key.dropFirst(agent.rawValue.count + 2))
        guard !keySuffix.isEmpty,
              let rawSessionId = raw["sessionId"] as? String,
              !rawSessionId.isEmpty else {
            return nil
        }

        let isUuidKey = agent.hasSessionTitles && Validation.isSessionUUID(keySuffix) && keySuffix == keySuffix.lowercased()
        let expectedShort = Validation.shortSessionId(keySuffix)
        let normalizedSessionId = isUuidKey ? rawSessionId.lowercased() : rawSessionId
        guard normalizedSessionId == expectedShort else { return nil }

        guard let rawDate = raw["lastEventAt"] as? String else { return nil }
        let lastEventAt: String
        if ISO8601Date.parse(rawDate) != nil {
            lastEventAt = rawDate
        } else {
            // Older versions accepted arbitrary timestamps before saving a pin.
            lastEventAt = ISO8601Date.string(from: fallbackDate)
        }

        if let rawCwd = raw["cwd"], !(rawCwd is NSNull) {
            guard let str = rawCwd as? String, Validation.sanitizeCwd(str) != nil else { return nil }
        }
        if let rawResume = raw["resumeId"], !(rawResume is NSNull) {
            guard agent.isResumable, let str = rawResume as? String, Validation.isSessionUUID(str) else { return nil }
        }

        var parsedJump: JumpTarget?
        if let rawJump = raw["jump"], !(rawJump is NSNull) {
            guard rawJump is [String: Any],
                  let jumpData = try? JSONSerialization.data(withJSONObject: rawJump),
                  let decodedJump = try? JSONDecoder().decode(JumpTarget.self, from: jumpData),
                  let validJump = SessionNavigation.validatePersistedJump(agent: agent, target: decodedJump) else {
                return nil
            }
            parsedJump = validJump
        }

        let cwd = (raw["cwd"] as? String).flatMap(Validation.sanitizeCwd)
        let resumeId: String? = {
            guard agent.isResumable else { return nil }
            if let str = raw["resumeId"] as? String, Validation.isSessionUUID(str) {
                return str.lowercased()
            }
            return isUuidKey ? keySuffix : nil
        }()
        if let resumeId, isUuidKey, resumeId != keySuffix { return nil }

        let lastPrompt = (raw["lastPrompt"] as? String).flatMap { Validation.truncate($0, max: 400) }
        var turnEnd: TurnEnd?
        if let teDict = raw["turnEnd"] as? [String: Any],
           let teType = (teDict["type"] as? String).flatMap(TurnEnd.Kind.init(rawValue:)),
           let teTs = teDict["timestamp"] as? String,
           ISO8601Date.parse(teTs) != nil {
            turnEnd = TurnEnd(type: teType, timestamp: teTs)
        }

        var recent: [LightEvent] = []
        if let rawRecent = raw["recent"] as? [Any] {
            for entry in rawRecent {
                if recent.count >= Self.recentCap { break }
                guard let ev = entry as? [String: Any],
                      let evAgent = (ev["agent"] as? String).flatMap(AgentId.init(rawValue:)),
                      let evType = (ev["type"] as? String).flatMap(EventType.init(rawValue:)),
                      let evTs = ev["timestamp"] as? String,
                      ISO8601Date.parse(evTs) != nil else {
                    continue
                }
                let evSid: String
                if let s = ev["sessionId"] as? String {
                    let short = Validation.shortSessionId(s)
                    evSid = isUuidKey ? short.lowercased() : short
                } else {
                    evSid = normalizedSessionId
                }
                let callId: String? = {
                    guard let c = ev["toolCallId"] as? String, !c.isEmpty, c.count <= 256 else { return nil }
                    return c
                }()
                var approvalId: Int?
                if let aid = ev["approvalId"] as? Int, aid > 0 {
                    approvalId = aid
                }
                recent.append(LightEvent(
                    agent: evAgent,
                    type: evType,
                    sessionId: evSid,
                    tool: (ev["tool"] as? String).flatMap { Validation.truncate($0, max: 80) },
                    toolTarget: (ev["toolTarget"] as? String).flatMap { Validation.truncate($0, max: 160) },
                    toolCallId: callId,
                    approvalId: approvalId,
                    message: (ev["message"] as? String).flatMap { Validation.truncate($0, max: 400) },
                    timestamp: evTs
                ))
            }
        }

        let state = SessionState(
            key: key,
            agent: agent,
            sessionId: normalizedSessionId,
            status: .idle,
            pinned: true,
            jumpTarget: nil,
            currentTool: nil,
            lastPrompt: lastPrompt,
            lastEventAt: lastEventAt,
            startedAt: nil,
            turnEnd: turnEnd,
            unreadApprovals: nil,
            recent: recent
        )
        return StoredSession(
            state: state,
            mainStatus: .idle,
            mainTurnEnd: turnEnd,
            subagents: [:],
            desktop: nil,
            jump: parsedJump,
            cwd: cwd,
            resumeId: resumeId,
            ended: true
        )
    }

    private func loadPinnedSessionsLocked(at filePath: String) {
        guard let data = FileManager.default.contents(atPath: filePath),
              let rawRoot = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = rawRoot["sessions"] as? [Any] else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: filePath)
        let fallbackDate = attributes?[.modificationDate] as? Date ?? Date()

        for entry in entries {
            guard let restored = Self.decodePinnedSession(entry, fallbackDate: fallbackDate) else { continue }
            let key = restored.state.key
            if let highestID = restored.state.recent.compactMap(\.approvalId).max() {
                approvalSequence = max(approvalSequence, highestID)
            }
            if var live = sessions[key] {
                // Keep events already received by a caller that attaches persistence late.
                live.state.pinned = true
                live.cwd = live.cwd ?? restored.cwd
                live.resumeId = live.resumeId ?? restored.resumeId
                live.jump = live.jump ?? restored.jump
                if !allowsDesktopLookup(live.jump) { live.desktop = nil }
                sessions[key] = live
                gcTimers.removeValue(forKey: key)?.cancel()
                continue
            }
            sessionOrder.append(key)
            sessions[key] = restored
            if findDesktopTarget != nil && allowsDesktopLookup(restored.jump) && restored.state.agent != .antigravity && getTitleSessionLocked(key: key) != nil {
                Task.detached { [weak self] in
                    _ = await self?.resolveSessionDestination(key: key)
                }
            }
        }
    }

    private func savePinnedSessionsLocked() {
        guard let filePath = pinnedFilePath else { return }
        var entries: [PersistedPinnedSession] = []
        for key in sessionOrder {
            guard let stored = sessions[key], stored.state.isPinned else { continue }
            entries.append(PersistedPinnedSession(
                key: stored.state.key,
                agent: stored.state.agent,
                sessionId: stored.state.sessionId,
                lastPrompt: stored.state.lastPrompt,
                lastEventAt: stored.state.lastEventAt,
                turnEnd: stored.state.turnEnd,
                recent: Array(stored.state.recent.prefix(Self.recentCap)),
                cwd: stored.cwd,
                resumeId: stored.resumeId,
                jump: stored.jump
            ))
        }
        let file = PersistedFile(version: 1, sessions: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(file) else { return }

        let dir = (filePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tmpPath = "\(filePath).\(ProcessInfo.processInfo.processIdentifier).tmp"
        do {
            try data.write(to: URL(fileURLWithPath: tmpPath))
            if FileManager.default.fileExists(atPath: filePath) {
                _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: filePath), withItemAt: URL(fileURLWithPath: tmpPath))
            } else {
                try FileManager.default.moveItem(atPath: tmpPath, toPath: filePath)
            }
        } catch {
            try? data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
        }
    }
}
