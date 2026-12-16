import Foundation
import LightCore
import SwiftUI

@MainActor
final class LightViewModel: ObservableObject {
    @Published private(set) var list = SessionList(AppStateSnapshot())
    @Published private(set) var sessionGroups: [SessionGroup] = []
    private(set) var sessions: [SessionState] = []
    @Published var presence: PresenceState = PresenceState()
    @Published private(set) var serviceStatus: ServiceStatus
    @Published private(set) var pinWarning: String?
    @Published var isPanelOpen: Bool = false
    @Published var showingDiagnostics: Bool = false
    @Published var pickedSession: String?
    @Published var isHoveringCapsule: Bool = false
    @Published var isDraggingCapsule: Bool = false
    @Published var now: Date = Date()
    @Published var showIdleSessions: Bool = true

    let runtime: AppRuntime
    let diagnostics: DiagnosticsModel
    var store: StateStore { runtime.store }
    var environment: [String: String] { runtime.configuration.environment }
    private var tickTimer: Timer?
    let opening: SessionOpening
    private var panelRevision = 0

    var onPanelOpenChanged: ((Bool) -> Void)?
    var onPanelContentChanged: (() -> Void)?

    init(runtime: AppRuntime) {
        self.runtime = runtime
        self.diagnostics = DiagnosticsModel(runtime: runtime)
        opening = SessionOpening(runtime: runtime, diagnostics: diagnostics)
        serviceStatus = runtime.status
        runtime.onSnapshot = { [weak self] in self?.receive($0) }
        runtime.onPresence = { [weak self] in self?.presence = $0 }
        runtime.onReceived = { [weak diagnostics] in diagnostics?.received($0, at: $1) }
        runtime.onStatus = { [weak self] status in
            guard let self else { return }
            self.serviceStatus = status
            if self.showingDiagnostics && self.isPanelOpen { self.diagnostics.refresh() }
            if self.runtime.configuration.isSmokeTest {
                if let port = self.runtime.listeningPort {
                    FileHandle.standardOutput.write(Data("LIGHT_TEST_PORT=\(port)\n".utf8))
                } else if status.readOnly {
                    FileHandle.standardOutput.write(Data("LIGHT_TEST_READ_ONLY=1\n".utf8))
                }
            }
        }
    }

    private func receive(_ snapshot: AppStateSnapshot) {
        sessions = snapshot.sessions
        pinWarning = snapshot.pinWarning
        list = SessionList(snapshot)
        sessionGroups = list.groups
        opening.discardStaleRequests()
        syncTickTimer()
        if isPanelOpen { onPanelContentChanged?() }
    }

    var visibleSessions: [SessionState] { list.visible }
    var activeSessions: [SessionState] { list.active }
    var activeByAgent: [AgentId: [SessionState]] { list.activeByAgent }
    var activeAgents: [AgentId] { list.activeAgents }

    var isMinimal: Bool { activeAgents.isEmpty }

    var globalStatus: AgentStatus {
        activeSessions.first?.status ?? .idle
    }

    var hasUnreadApprovals: Bool { list.hasUnreadApprovals }

    var isReadOnly: Bool { serviceStatus.readOnly }

    var expandedSessionKey: String? {
        let displayed = sessionGroups.filter { showIdleSessions || $0.activity.status != .idle }
        if let picked = pickedSession {
            if picked == "__none__" { return nil }
            if displayed.contains(where: { $0.id == picked || $0.children.contains { $0.key == picked } }) { return picked }
        }
        return sessionGroups.first(where: { $0.activity.status != .idle })?.activity.key
    }

    // MARK: - Lifecycle

    func startServices() { runtime.start() }

    func stopServices() {
        diagnostics.dismiss()
        tickTimer?.invalidate()
        tickTimer = nil
        runtime.stop()
    }

    // MARK: - Panel & Interaction

    func clickCapsule(agent: AgentId?) {
        let session = agent.flatMap { activeByAgent[$0]?.first }
        let expandedKey = expandedSessionKey
        let expandedAgent = visibleSessions.first { $0.key == expandedKey }?.agent

        // Matches user's chosen UX:
        // - If panel is already open and user clicks the same agent, empty capsule, or while in diagnostics -> close.
        // - If panel is already open and user clicks a DIFFERENT agent -> switch expanded session directly.
        if isPanelOpen && (session == nil || expandedAgent == agent || showingDiagnostics) {
            closePanel()
            return
        }
        pickedSession = session?.key
        openPanel()
    }

    func openPanel() {
        panelRevision &+= 1
        showingDiagnostics = false
        let wasOpen = isPanelOpen
        isPanelOpen = true
        if !wasOpen {
            runtime.refreshPresence()
            onPanelOpenChanged?(true)
        } else {
            onPanelContentChanged?()
        }
        syncTickTimer()
        store.setPanelTitlesVisible(isPanelOpen && !showingDiagnostics)
        refreshDesktopDestinations()
    }

    func openDiagnostics() {
        panelRevision &+= 1
        showingDiagnostics = true
        store.setPanelTitlesVisible(isPanelOpen && !showingDiagnostics)
        diagnostics.refresh()
        let wasOpen = isPanelOpen
        isPanelOpen = true
        if !wasOpen {
            onPanelOpenChanged?(true)
        } else {
            onPanelContentChanged?()
        }
    }

    func backFromDiagnostics() {
        diagnostics.dismiss()
        showingDiagnostics = false
        onPanelContentChanged?()
        store.setPanelTitlesVisible(isPanelOpen && !showingDiagnostics)
    }

    func closePanel() {
        guard isPanelOpen else { return }
        isPanelOpen = false
        diagnostics.dismiss()
        store.setPanelTitlesVisible(isPanelOpen && !showingDiagnostics)
        onPanelOpenChanged?(false)
        syncTickTimer()
    }

    // MARK: - Actions

    func clearEvents() {
        guard !isReadOnly else { return }
        store.clearEvents()
    }

    func removeSession(_ key: String) {
        guard !isReadOnly else { return }
        store.removeSession(key: key)
    }

    func togglePin(_ session: SessionState) {
        guard !isReadOnly else { return }
        store.setPinned(key: session.key, pinned: !session.isPinned)
    }

    func acknowledgeApproval(sessionKey: String, approvalId: Int) {
        guard !isReadOnly else { return }
        store.acknowledgeApproval(key: sessionKey, id: approvalId)
    }

    func acknowledgeAllApprovals(sessionKey: String) {
        guard !isReadOnly else { return }
        store.acknowledgeAllApprovals(key: sessionKey)
    }

    func effectiveJumpTarget(for session: SessionState) -> JumpTargetKind? {
        guard let kind = session.jumpTarget else { return nil }
        if let app = kind.desktopApp, !presence.isInstalled(app) {
            return nil
        }
        return kind
    }

    func openSession(_ session: SessionState, allowUnverifiedRestore: Bool = false) {
        let revision = panelRevision
        opening.open(session, restore: allowUnverifiedRestore) { [weak self] in
            guard let self, self.panelRevision == revision else { return }
            self.closePanel()
        }
    }

    // MARK: - Titles & Timers

    func title(for session: SessionState) -> String? { list.title(for: session) }

    private func refreshDesktopDestinations() {
        for session in visibleSessions where session.agent == .claudeCode || session.agent == .codex {
            guard presence.isInstalled(agent: session.agent) else { continue }
            guard effectiveJumpTarget(for: session) == nil else { continue }
            let key = session.key
            let storeRef = self.store
            Task.detached {
                _ = await storeRef.resolveSessionDestination(key: key)
            }
        }
    }

    private func syncTickTimer() {
        let hasRunning = activeSessions.contains {
            (($0.status == .working || $0.status == .waiting) && $0.startedAt != nil) || $0.activeSubagentCount > 0
        }
        let hasIdle = isPanelOpen && visibleSessions.contains { $0.status == .idle }
        if !hasRunning && !hasIdle {
            tickTimer?.invalidate()
            tickTimer = nil
            return
        }
        let interval: TimeInterval = hasRunning ? 1.0 : 30.0
        if let existing = tickTimer, abs(existing.timeInterval - interval) < 0.01 {
            return
        }
        tickTimer?.invalidate()
        now = Date()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.now = Date()
            }
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }
}
