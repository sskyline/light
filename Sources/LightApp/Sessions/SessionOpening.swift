import Foundation
import LightCore
import Observation

/// Each row owns its progress and any offer to reopen a Rex tab.
@MainActor @Observable
final class SessionOpening {
    private struct Failure {
        let request: NavigationRequest
        let response: OpenSessionResponse
    }

    private let runtime: AppRuntime
    private let navigator: SessionNavigator
    private let diagnostics: DiagnosticsModel
    private var pending: [String: NavigationRequest] = [:]
    private var failures: [String: Failure] = [:]

    init(runtime: AppRuntime, diagnostics: DiagnosticsModel) {
        self.runtime = runtime
        self.diagnostics = diagnostics
        navigator = SessionNavigator(store: runtime.store, presence: runtime.presence, configuration: runtime.configuration)
    }

    func isOpening(_ key: String) -> Bool { pending[key] != nil }
    func failure(_ key: String) -> OpenSessionResponse? { failures[key]?.response }

    func discardStaleRequests() {
        for (key, request) in pending where !runtime.store.isCurrent(request) { pending[key] = nil }
        for (key, failure) in failures where !runtime.store.isCurrent(failure.request) { failures[key] = nil }
    }

    func open(_ session: SessionState, restore: Bool, onOpened: @escaping () -> Void) {
        let key = session.key
        guard pending[key] == nil else { return }
        let store = runtime.store
        let request: NavigationRequest
        if restore {
            guard let failure = failures[key], failure.response.canResumeInNewTab,
                  store.isCurrent(failure.request) else { return }
            request = failure.request
        } else {
            guard let current = store.navigationRequest(for: session) else { return }
            request = current
        }
        pending[key] = request
        failures[key] = nil
        Task { [weak self, navigator] in
            let response = await navigator.open(request, allowUnverifiedRestore: restore)
            guard let self, store.isCurrent(request) else { return }
            self.pending[key] = nil
            if response.opened {
                if store.finishNavigation(request, acknowledge: !self.runtime.status.readOnly) { onOpened() }
            } else {
                self.failures[key] = Failure(request: request, response: response)
                self.diagnostics.recordFailure(JumpFailureRecord(
                    at: ISO8601Date.formatZhDateTime(), target: request.kind.rawValue,
                    reason: response.message ?? "打开失败，请检查应用、分屏或系统自动化权限。"
                ))
            }
        }
    }
}
