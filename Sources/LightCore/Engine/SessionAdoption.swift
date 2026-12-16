import Foundation

extension SessionEngine {
    /// Metadata can arrive after an independent row, its children and even its pin already exist.
    /// Transfer them as a single state change before publishing either row.
    mutating func adopt(_ child: SessionIdentity, into parent: SessionIdentity, name: String?,
                        childID: String? = nil, at now: SessionTime, changes: inout SessionChanges) {
        guard child != parent, !ignored.contains(parent.key), !ignored.contains(child.key) else { return }
        let id = childID ?? child.id
        let label = Validation.sanitizeSubagentName(name) ?? routes[child.key]?.name
        if routes[child.key]?.parent != parent {
            for (key, route) in routes where route.parent == child { routes[key]?.parent = parent }
        }
        guard let row = sessions[child.key] else {
            routes[child.key] = ChildRoute(parent: parent, id: id, name: label)
            return
        }
        remove(child.key, changes: &changes)
        routes[child.key] = ChildRoute(parent: parent, id: id, name: label)
        var root = sessions[parent.key] ?? SessionRecord(identity: parent, lastEventAt: row.lastEventAt, cwd: row.cwd)
        let wasActive = root.active
        let childTask = row.asChild(id: id, name: label, now: now.uptime, timeouts: timeouts)
        root.children[id] = childTask
        for (grandID, task) in row.children where grandID != id { root.children[grandID] = task }
        root.trimChildren()

        for item in row.unread.reversed() {
            var alert = item
            alert.sessionId = parent.displayID
            alert.message = Self.childMessage(childTask.state.name, item)
            root.unread.insert(alert, at: 0)
            root.record(alert)
        }
        if let deadline = row.denialDeadline {
            root.denialDeadline = max(root.denialDeadline ?? deadline, deadline)
        }
        if let deadline = row.errorDeadline {
            root.errorDeadline = max(root.errorDeadline ?? deadline, deadline)
            if var alert = row.recent.first(where: { $0.type == .error }) {
                alert.sessionId = parent.displayID
                alert.message = Self.childMessage(childTask.state.name, alert)
                root.record(alert)
            }
        }
        // Never substitute the child's ID or terminal for the root's resume target.
        root.isPinned = root.isPinned || row.isPinned
        if (ISO8601Date.parse(row.lastEventAt) ?? .distantPast) > (ISO8601Date.parse(root.lastEventAt) ?? .distantPast) {
            root.lastEventAt = row.lastEventAt
        }
        root.reconcileChildren(wasActive: wasActive, at: root.lastEventAt, now: now.uptime, timeouts: timeouts)
        root.scheduleGC(at: now.uptime, timeouts: timeouts)
        put(root, changes: &changes)
        changes.savePins = changes.savePins || root.isPinned
    }
}

private extension SessionRecord {
    func asChild(id: String, name: String?, now: TimeInterval, timeouts: SessionTimeouts) -> ChildTask {
        // Nested workers are transferred separately. Do not turn their aggregate into another running worker.
        let ownStatus: AgentStatus
        if let activity = turn.activity {
            ownStatus = activity == .waiting ? .waiting : .working
        } else if hasAlert && !children.values.contains(where: { $0.state.isFailure }) {
            ownStatus = status
        } else {
            ownStatus = .done
        }
        let running = turn.activity != nil
        let failure = recent.first { $0.type == .error || $0.type == .autoApprovalFailed }
        let task = SubagentState(
            id: id, name: name ?? Validation.sanitizeSubagentName(lastPrompt), status: ownStatus,
            currentTool: running ? turn.currentTool : nil,
            currentAction: running ? ToolActivity.currentToolAction(snapshot()) : nil,
            message: ownStatus == .error || ownStatus == .autoApprovalFailed ? failure?.message : nil,
            startedAt: turn.startedAt ?? lastEventAt, lastEventAt: lastEventAt,
            endedAt: running ? nil : turn.end?.timestamp ?? lastEventAt
        )
        let interval = ownStatus == .waiting ? timeouts.staleWaitingSeconds : timeouts.subagentStaleWorkingSeconds
        return ChildTask(state: task, turn: turn.identity, deadline: running ? min(activityDeadline ?? now + interval, now + interval) : nil)
    }
}
