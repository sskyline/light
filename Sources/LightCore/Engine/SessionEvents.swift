import Foundation

extension SessionEngine {
    mutating func ingest(_ raw: RawIncomingEvent, at now: SessionTime, changes: inout SessionChanges) {
        let identity = SessionIdentity(agent: raw.agent, rawID: raw.sessionId)
        let timestamp = raw.timestamp.flatMap { ISO8601Date.parse($0) == nil ? nil : $0 } ?? now.timestamp
        var event = LightEvent(
            agent: raw.agent, type: raw.type, sessionId: identity.displayID,
            tool: Validation.truncate(raw.tool, max: 80), toolTarget: Validation.truncate(raw.toolTarget, max: 160),
            toolCallId: raw.toolCallId.flatMap { (1...256).contains($0.count) ? $0 : nil },
            message: Validation.truncate(raw.message, max: 400), timestamp: timestamp
        )
        changes.event = event
        guard !ignored.contains(identity.key) else { return }
        if let route = routeChild(identity, raw: raw, at: now, changes: &changes) {
            guard !ignored.contains(route.parent.key) else { return }
            ingestChild(route, source: identity, raw: raw, event: event, at: now, changes: &changes)
            if event.type == .sessionEnd, changes.changed { routes.removeValue(forKey: identity.key) }
            return
        }

        let previous = sessions[identity.key]
        var session = previous ?? SessionRecord(identity: identity, lastEventAt: timestamp)
        let internalPrompt = raw.isContinuation
        let startsTurn = event.type == .userPrompt && !internalPrompt
        // A retried Hook must not reopen a finished turn or clear its outstanding alerts.
        if startsTurn, session.lastPrompt == event.message, session.turn.identity.repeatsStart(raw.turnId) { return }
        if event.type == .sessionStart { session.turn = SessionTurn() }
        // Mid-turn steer or async input answers share the active Codex turn and must keep its original timer.
        let sameTurnPrompt: Bool = {
            guard startsTurn, session.turn.end == nil else { return false }
            if session.turn.identity.matches(raw.turnId) { return true }
            return event.agent == .codex && session.active && (raw.turnId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }()
        guard session.turn.identity.accept(raw.turnId, starting: startsTurn && !sameTurnPrompt) else { return }
        // Some Codex children emit tool events under a finished parent. Only a prompt restarts it.
        if event.agent == .codex, session.turn.end != nil,
           event.type.isToolEvent || event.type == .approvalRequest { return }

        session.cwd = Validation.sanitizeCwd(raw.cwd) ?? session.cwd
        if previous == nil || raw.terminalProvided || raw.terminal != nil || event.type == .sessionStart {
            changes.host = .init(key: identity.key, terminal: raw.terminal, preserveExisting: event.type == .sessionEnd)
        }
        if event.type == .sessionEnd {
            guard session.isPinned || !session.unread.isEmpty else {
                remove(identity.key, changes: &changes)
                return
            }
            session.endSession()
            routes = routes.filter { $0.value.parent != identity }
            put(session, changes: &changes)
            changes.savePins = session.isPinned
            return
        }

        let finalDenial = event.agent == .antigravity && event.type == .error && raw.autoApprovalFailed &&
            !(session.recent.first?.type == .autoApprovalFailed && session.recent.first?.message == event.message)
        if finalDenial || event.type == .autoApprovalFailed {
            var denial = event
            denial.type = .autoApprovalFailed
            denial.approvalId = nextApprovalID()
            session.unread.insert(denial, at: 0)
            if finalDenial { session.record(denial) } else { event = denial }
        } else if startsTurn {
            session.unread.removeAll()
        }
        if event.type != .approvalRequest && !internalPrompt { session.record(event) }
        changes.event = event

        session.lastEventAt = timestamp
        session.applyMainEvent(event, continuation: internalPrompt, preservesTurnStart: sameTurnPrompt,
                               at: now.uptime, timeouts: timeouts)
        session.scheduleGC(at: now.uptime, timeouts: timeouts)
        let urgent = !event.type.isToolEvent && event.type != .notification && event.type != .sessionStart
        put(session, changes: &changes, immediate: urgent)
        if session.isPinned && (event.type.isMilestone || event.type == .sessionStart || event.type == .autoApprovalFailed ||
            session.cwd != previous?.cwd) { changes.savePins = true }
    }

    mutating func recordDenial(thread: String, turn: String?, reason: String?, at now: SessionTime,
                               changes: inout SessionChanges) {
        let key = SessionIdentity(agent: .codex, rawID: thread).key
        if routes[key] == nil {
            guard var session = sessions[key], session.turn.identity.accept(turn, starting: false) else { return }
            if session.status == .idle || session.turn.end != nil {
                // A late review belongs in history and the unread list, without reviving a completed task.
                let timestamp = session.turn.end?.timestamp ?? session.lastEventAt
                let event = LightEvent(agent: .codex, type: .autoApprovalFailed, sessionId: session.identity.displayID,
                                       approvalId: nextApprovalID(), message: Validation.truncate(reason, max: 400), timestamp: timestamp)
                session.unread.insert(event, at: 0)
                let stopIndex = session.recent.firstIndex {
                    $0.type.rawValue == session.turn.end?.type.rawValue && $0.timestamp == timestamp
                }
                session.recent.insert(event, at: stopIndex.map { $0 + 1 } ?? 0)
                if session.recent.count > Self.recentCap { session.recent.removeLast() }
                session.gcDeadline = nil
                changes.savePins = session.isPinned
                put(session, changes: &changes)
                return
            }
        }
        ingest(RawIncomingEvent(agent: .codex, type: .autoApprovalFailed, sessionId: thread,
                                turnId: turn, message: reason), at: now, changes: &changes)
    }
}

private extension RawIncomingEvent {
    var isContinuation: Bool {
        guard type == .userPrompt else { return false }
        if isInternalPrompt { return true }
        guard agent == .claudeCode, let text = message?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return text.hasPrefix("<agent-message") || text.hasPrefix("<task-notification")
    }
}

private extension SessionRecord {
    mutating func endSession() {
        turn.identity.close()
        turn = SessionTurn(identity: turn.identity, end: turn.end)
        children.removeAll()
        clearAlerts()
        activityDeadline = nil
        doneDeadline = nil
        gcDeadline = nil
    }

    mutating func applyMainEvent(_ event: LightEvent, continuation: Bool, preservesTurnStart: Bool = false,
                                 at now: TimeInterval, timeouts: SessionTimeouts) {
        let timestamp = event.timestamp
        switch event.type {
        case .sessionStart:
            children.removeAll()
            clearAlerts()
            doneDeadline = nil
            lastPrompt = nil
        case .userPrompt, .toolUse, .toolResult, .approvalRequest:
            if event.type == .userPrompt && !continuation {
                children = children.filter { $0.value.state.isRunning }
                clearAlerts()
                if !preservesTurnStart {
                    turn.startedAt = timestamp
                    turn.suspendedStartedAt = nil
                }
                lastPrompt = event.message
            }
            turn.activity = event.type == .approvalRequest ? .waiting : .working
            turn.end = nil
            doneDeadline = nil
            if turn.startedAt == nil { turn.startedAt = turn.suspendedStartedAt ?? timestamp }
            turn.suspendedStartedAt = nil
            turn.toolEvent = (event.type == .toolUse || event.type == .approvalRequest) ? event : nil
        case .autoApprovalFailed:
            turn.activity = nil
            turn.toolEvent = nil
            denialDeadline = now + timeouts.staleWaitingSeconds
            doneDeadline = nil
        case .stop:
            turn.finish(.stop, at: timestamp)
            doneDeadline = active || hasAlert ? nil : now + timeouts.doneLingerSeconds
        case .interrupt:
            turn.finish(.interrupt, at: timestamp)
            for (id, child) in children where child.state.isRunning { children[id]?.finish(at: timestamp) }
            turn.startedAt = nil
            doneDeadline = nil
            clearAlerts()
        case .error:
            turn.finish(.error, at: timestamp)
            errorDeadline = now + timeouts.errorLingerSeconds
            doneDeadline = nil
        case .notification, .sessionEnd, .subagentStart, .subagentStop:
            return
        }
        updateActivityDeadline(at: now, timeouts: timeouts)
    }
}
