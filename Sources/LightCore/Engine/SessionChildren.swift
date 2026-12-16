import Foundation

struct ChildRoute: Sendable {
    var parent: SessionIdentity
    let id: String
    var name: String?
}

extension SessionEngine {
    func root(of identity: SessionIdentity) -> SessionIdentity {
        // Adoption always rewrites existing descendant routes to point directly at their root.
        routes[identity.key]?.parent ?? identity
    }

    mutating func routeChild(_ identity: SessionIdentity, raw: RawIncomingEvent, at now: SessionTime,
                             changes: inout SessionChanges) -> ChildRoute? {
        let subID = Validation.sanitizeSubagentId(raw.subagentId)
        let name = Validation.sanitizeSubagentName(raw.subagentName)
        if let parentID = raw.parentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !parentID.isEmpty {
            let parent = SessionIdentity(agent: identity.agent, rawID: parentID)
            let target = root(of: parent)
            if parent != identity, target != identity {
                let route = ChildRoute(parent: target, id: subID ?? identity.id, name: name ?? routes[identity.key]?.name)
                if !ignored.contains(target.key) {
                    adopt(identity, into: target, name: route.name, childID: route.id, at: now, changes: &changes)
                }
                return route
            }
        }
        if let known = routes[identity.key], subID == nil || subID == known.id {
            return ChildRoute(parent: known.parent, id: known.id, name: name ?? known.name)
        }
        if let subID { return ChildRoute(parent: root(of: identity), id: subID, name: name) }
        if raw.type == .subagentStart || raw.type == .subagentStop {
            return ChildRoute(parent: root(of: identity), id: "subagent", name: name)
        }
        return nil
    }

    mutating func ingestChild(_ route: ChildRoute, source: SessionIdentity, raw: RawIncomingEvent, event: LightEvent,
                              at now: SessionTime, changes: inout SessionChanges) {
        guard event.type != .sessionStart else { return }
        let timestamp = event.timestamp
        let previous = sessions[route.parent.key]
        // Some clients report a child under the root's ID, others run it in its own terminal.
        let fromRoot = source == route.parent
        var session = previous ?? SessionRecord(identity: route.parent, lastEventAt: timestamp,
                                                cwd: fromRoot ? Validation.sanitizeCwd(raw.cwd) : nil)
        let existing = session.children[route.id]
        if event.type == .notification && existing?.state.isRunning != true { return }
        if event.type == .toolResult, let existing, !existing.state.isRunning,
           let ended = ISO8601Date.parse(existing.state.endedAt ?? existing.state.lastEventAt),
           let incoming = ISO8601Date.parse(timestamp), incoming.timeIntervalSince(ended) <= 2 { return }
        var child = existing ?? ChildTask(state: SubagentState(id: route.id, name: route.name, status: .working,
                                                               startedAt: timestamp, lastEventAt: timestamp))
        let starting = event.type == .subagentStart || event.type == .userPrompt
        guard child.turn.accept(raw.turnId, starting: starting) else { return }
        if let name = route.name { child.state.name = name }
        let wasActive = session.active
        let previousStatus = session.status
        child.apply(event, at: now.uptime, timeouts: timeouts)
        if event.type == .autoApprovalFailed || event.type == .error {
            var alert = event
            alert.sessionId = session.identity.displayID
            alert.message = Self.childMessage(child.state.name, alert)
            if event.type == .autoApprovalFailed {
                alert.approvalId = nextApprovalID()
                session.unread.insert(alert, at: 0)
                session.denialDeadline = now.uptime + timeouts.staleWaitingSeconds
            } else {
                session.errorDeadline = now.uptime + timeouts.errorLingerSeconds
            }
            session.doneDeadline = nil
            session.record(alert)
            changes.savePins = changes.savePins || session.isPinned
        }
        if previous == nil && fromRoot {
            changes.host = .init(key: session.key, terminal: raw.terminal, preserveExisting: false)
        }
        session.children[route.id] = child
        session.trimChildren()
        session.lastEventAt = timestamp
        session.reconcileChildren(wasActive: wasActive, at: timestamp, now: now.uptime, timeouts: timeouts)
        session.scheduleGC(at: now.uptime, timeouts: timeouts)
        let urgent = previous == nil || previousStatus != session.status || (!event.type.isToolEvent && event.type != .notification)
        put(session, changes: &changes, immediate: urgent)
    }

    static func childMessage(_ name: String?, _ event: LightEvent) -> String {
        let fallback = event.type == .error ? "子代理执行出错" : "子代理自动审批失败"
        let body = event.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (name.map { "[\($0)] " } ?? "") + (body.flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
        return Validation.truncate(text, max: 400) ?? fallback
    }
}

private extension ChildTask {
    mutating func apply(_ event: LightEvent, at now: TimeInterval, timeouts: SessionTimeouts) {
        state.lastEventAt = event.timestamp
        switch event.type {
        case .subagentStart, .userPrompt:
            if state.endedAt != nil { state.startedAt = event.timestamp }
            state.status = .working
            state.currentTool = nil
            state.currentAction = nil
            state.message = nil
            state.endedAt = nil
        case .toolUse, .approvalRequest:
            state.status = event.type == .toolUse ? .working : .waiting
            state.endedAt = nil
            state.currentTool = event.tool ?? event.message
            state.currentAction = ToolActivity.knownAction(tool: event.tool, message: event.message, toolTarget: event.toolTarget)
                ?? ToolActivity.toolActivityLabel(event)
        case .toolResult:
            state.status = .working
            state.endedAt = nil
            state.currentTool = nil
            state.currentAction = nil
        case .subagentStop, .stop, .interrupt, .sessionEnd:
            finish(at: event.timestamp)
        case .autoApprovalFailed, .error:
            state.status = event.type == .error ? .error : .autoApprovalFailed
            state.currentTool = nil
            state.currentAction = nil
            state.message = event.message
            state.endedAt = event.timestamp
        case .notification, .sessionStart:
            break
        }
        deadline = state.isRunning ? now + (state.status == .waiting ? timeouts.staleWaitingSeconds : timeouts.subagentStaleWorkingSeconds) : nil
    }
}

extension SessionRecord {
    mutating func trimChildren() {
        let overflow = children.count - SessionEngine.subagentCap
        guard overflow > 0 else { return }
        let finished = children.values.map(\.state).filter { !$0.isRunning }.sorted { a, b in
            if a.isFailure != b.isFailure { return !a.isFailure }
            let ta = ISO8601Date.parse(a.endedAt ?? a.lastEventAt) ?? .distantPast
            let tb = ISO8601Date.parse(b.endedAt ?? b.lastEventAt) ?? .distantPast
            return ta == tb ? a.id < b.id : ta < tb
        }
        for task in finished.prefix(overflow) { children.removeValue(forKey: task.id) }
    }
}
