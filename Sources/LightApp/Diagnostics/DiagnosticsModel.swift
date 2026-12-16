import Foundation
import LightCore
import Observation

/// Short-lived diagnostics queries are independent of the session list.
/// A user-initiated installation can finish after the panel closes.
@MainActor @Observable
final class DiagnosticsModel {
    private(set) var report: ConnectionReport?
    private(set) var error = ""
    private(set) var isInstalling = false

    private let runtime: AppRuntime
    @ObservationIgnored private var query: Task<Void, Never>?
    @ObservationIgnored private var lastReceived: [AgentId: String] = [:]
    @ObservationIgnored private var lastFailure: JumpFailureRecord?
    @ObservationIgnored private var lastInstall: InstallOutcome?
    @ObservationIgnored private var visible = false

    init(runtime: AppRuntime) { self.runtime = runtime }

    func received(_ agent: AgentId, at timestamp: String) {
        guard lastReceived[agent] != timestamp else { return }
        lastReceived[agent] = timestamp
        guard visible, var current = report else { return }
        if let i = current.adapters.firstIndex(where: { $0.agent == agent }) {
            current.adapters[i].received = timestamp
        } else if agent == .trae {
            current.adapters.append(traeConnection(at: timestamp))
        } else {
            return
        }
        report = current
    }

    func recordFailure(_ failure: JumpFailureRecord) {
        lastFailure = failure
        if visible { report?.lastFailure = failure }
    }

    func dismiss() {
        visible = false
        query?.cancel()
        query = nil
    }

    func refresh() {
        visible = true
        error = ""
        query?.cancel()
        let config = runtime.configuration
        let store = runtime.store
        query = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let workspaces = store.recentWorkspaces()
            let fallback = FileManager.default.currentDirectoryPath
            let current = fallback == "/" ? nil : fallback
            let adapters = HookInstaller.readHookConnections(
                homeDir: config.homeOverride, env: config.adapterEnvironment,
                claudeWorkspace: workspaces[.claudeCode] ?? current
            )
            let checkTrust = !config.isSmokeTest && FileManager.default.fileExists(atPath: config.paths.codexFile)
            await self?.show(adapters, checkingTrust: checkTrust)
            guard checkTrust, !Task.isCancelled else { return }
            let cwd = workspaces[.codex] ?? current ?? config.paths.homeDir
            let assessment = HookDiagnostics.codexTrust(environment: config.environment, workspace: cwd)
            await self?.showTrust(assessment)
        }
    }

    private func show(_ adapters: [AdapterConnection], checkingTrust: Bool) {
        guard !Task.isCancelled, visible else { return }
        var connections = adapters.map { adapter in
            var value = adapter
            if let id = adapter.agent { value.received = lastReceived[id] }
            if checkingTrust && adapter.agent == .codex {
                value.assessment = HookAssessment("正在查询 Hook 信任状态…")
            }
            return value
        }
        if let time = lastReceived[.trae] { connections.append(traeConnection(at: time)) }
        report = ConnectionReport(service: runtime.status, adapters: connections,
                                  lastFailure: lastFailure, lastInstall: lastInstall)
    }

    private func showTrust(_ value: HookAssessment) {
        guard visible, !Task.isCancelled, let index = report?.adapters.firstIndex(where: { $0.agent == .codex }) else { return }
        report?.adapters[index].assessment = value
    }

    private func traeConnection(at time: String) -> AdapterConnection {
        AdapterConnection(agent: .trae, name: "Trae", configured: true, status: "外部事件源",
                          configPath: nil, received: time)
    }

    func install() {
        guard !isInstalling else { return }
        guard let port = runtime.listeningPort else {
            error = "请先恢复本地事件服务"
            return
        }
        guard let binary = BundledHook.locate() else {
            error = "找不到内置的 light-hook 执行程序，请重新构建应用。"
            return
        }
        let config = runtime.configuration
        isInstalling = true
        error = ""
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = HookInstaller.installHooks(sourceHookBinary: binary, userDataPath: config.dataDir,
                                                    port: Int(port), homeDir: config.homeOverride,
                                                    env: config.adapterEnvironment)
            let targets = [result.claude, result.codex, result.antigravity]
            let failures = targets.filter { $0.error != nil }
            let outcome = InstallOutcome(
                ok: failures.isEmpty,
                summary: !failures.isEmpty
                    ? failures.map(\.target).joined(separator: "、") + " 接入失败"
                    : (targets.contains(where: \.changed) ? "Hooks 配置已更新" : "Hooks 配置已是最新"),
                detail: HookInstaller.formatInstallResult(result)
            )
            await self?.finish(outcome)
        }
    }

    private func finish(_ outcome: InstallOutcome) {
        lastInstall = outcome
        isInstalling = false
        if visible { refresh() }
    }
}
