import Foundation
import LightCore
import Observation

@MainActor @Observable
final class LightViewModel {
    private enum Page { case closed, sessions, diagnostics }

    let runtime: AppRuntime
    let diagnostics: DiagnosticsModel
    let opening: SessionOpening
    let clock = DisplayClock()
    private(set) var list = SessionList(AppStateSnapshot())
    private(set) var presence = PresenceState()
    private(set) var serviceStatus: ServiceStatus
    private(set) var pinWarning: String?
    private var page: Page = .closed
    var selection = SessionSelection.automatic
    var revealSessionKey: String?
    var isHoveringCapsule = false
    var isDraggingCapsule = false
    var showIdleSessions = true { didSet { syncClock() } }

    @ObservationIgnored private var panelRevision = 0
    @ObservationIgnored var onPanelOpenChanged: ((Bool) -> Void)?
    @ObservationIgnored var onPanelContentChanged: (() -> Void)?

    init(runtime: AppRuntime) {
        self.runtime = runtime
        let diagnostics = DiagnosticsModel(runtime: runtime)
        self.diagnostics = diagnostics
        opening = SessionOpening(runtime: runtime, diagnostics: diagnostics)
        serviceStatus = runtime.status
        runtime.onSnapshot = { [weak self] in self?.receive($0) }
        runtime.onPresence = { [weak self] in self?.presence = $0 }
        runtime.onReceived = { [weak diagnostics] in diagnostics?.received($0, at: $1) }
        runtime.onStatus = { [weak self] status in
            guard let self else { return }
            self.serviceStatus = status
            if self.showingDiagnostics { self.diagnostics.refresh() }
        }
    }

    var store: StateStore { runtime.store }
    var isPanelOpen: Bool { page != .closed }
    var showingDiagnostics: Bool { page == .diagnostics }
    var isReadOnly: Bool { serviceStatus.readOnly }
    var expandedSessionKey: String? { selection.expandedKey(in: list, showIdle: showIdleSessions) }

    private func receive(_ snapshot: AppStateSnapshot) {
        pinWarning = snapshot.pinWarning
        list = SessionList(snapshot)
        opening.discardStaleRequests()
        syncClock()
        if page == .sessions { onPanelContentChanged?() }
    }

    private func syncClock() {
        clock.update(for: list, sessionsVisible: page == .sessions, showIdle: showIdleSessions)
    }

    func stopServices() {
        diagnostics.dismiss()
        clock.stop()
        runtime.stop()
    }

    func clickCapsule(agent: AgentId?) {
        let session = agent.flatMap { list.activeByAgent[$0]?.first }
        let expandedKey = expandedSessionKey
        let expandedAgent = list.visible.first { $0.key == expandedKey }?.agent
        if isPanelOpen && (session == nil || expandedAgent == agent || showingDiagnostics) {
            closePanel()
            return
        }
        selection = session.map { .selected($0.key) } ?? .automatic
        revealSessionKey = session?.key
        openPanel()
    }

    func openPanel() { show(.sessions) }
    func openDiagnostics() { show(.diagnostics) }
    func backFromDiagnostics() { show(.sessions) }
    func closePanel() { if isPanelOpen { show(.closed) } }

    private func show(_ target: Page) {
        let wasOpen = isPanelOpen
        panelRevision &+= 1
        page = target
        if target != .sessions { revealSessionKey = nil }
        if target == .diagnostics { diagnostics.refresh() } else { diagnostics.dismiss() }
        store.setPanelTitlesVisible(target == .sessions)
        if target == .sessions {
            if !wasOpen { runtime.refreshPresence() }
            store.refreshMissingDestinations()
        }
        syncClock()
        if wasOpen != isPanelOpen { onPanelOpenChanged?(isPanelOpen) }
        else { onPanelContentChanged?() }
    }

    func clearEvents() {
        guard !isReadOnly else { return }
        store.submit(.clearEvents)
    }

    func removeSession(_ key: String) {
        guard !isReadOnly else { return }
        store.submit(.remove(key))
    }

    func togglePin(_ session: SessionState) {
        guard !isReadOnly else { return }
        store.submit(.pin(key: session.key, pinned: !session.isPinned))
    }

    func acknowledgeDisplayedApprovals(_ session: SessionState) {
        guard !isReadOnly else { return }
        let ids = Set((session.unreadApprovals ?? []).compactMap(\.approvalId))
        store.submit(.acknowledge(key: session.key, approvalIDs: ids))
    }

    func effectiveJumpTarget(for session: SessionState) -> JumpTargetKind? {
        guard let kind = session.jumpTarget else { return nil }
        if let app = kind.desktopApp, !presence.isInstalled(app) { return nil }
        return kind
    }

    func openSession(_ session: SessionState, allowUnverifiedRestore: Bool = false) {
        let revision = panelRevision
        opening.open(session, restore: allowUnverifiedRestore) { [weak self] in
            guard let self, self.panelRevision == revision else { return }
            self.closePanel()
        }
    }
}
