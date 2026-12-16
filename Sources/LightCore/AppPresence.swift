import AppKit
import Foundation

public final class PresenceWatcher: @unchecked Sendable {
    public typealias ProbeClosure = @Sendable (String) -> Bool

    private let lock = NSLock()
    private var state = PresenceState()
    private var stateVersion: UInt64 = 0
    private var lastNotifiedVersion: UInt64 = 0
    private var drainingNotifications = false
    private var lifecycleVersion: UInt64 = 0
    private var nextProbeSeq: UInt64 = 0
    private var appliedProbeSeq: UInt64 = 0
    private var targetVersions: [SwitchTarget: UInt64] = [:]
    private var started = false
    private let probeBundleInstalled: ProbeClosure
    private var onChange: @Sendable (PresenceState) -> Void

    public init(
        probeBundleInstalled: @escaping ProbeClosure = { PresenceWatcher.defaultProbe(bundleID: $0) },
        onChange: @escaping @Sendable (PresenceState) -> Void = { _ in }
    ) {
        self.probeBundleInstalled = probeBundleInstalled
        self.onChange = onChange
    }

    func setChangeHandler(_ handler: @escaping @Sendable (PresenceState) -> Void) {
        lock.lock()
        onChange = handler
        lock.unlock()
    }

    public static func defaultProbe(bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    public func getState() -> PresenceState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    public func start(probeImmediately: Bool = true) {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lifecycleVersion &+= 1
        lock.unlock()
        if probeImmediately { probeNow() }
    }

    public func stop() {
        lock.lock()
        started = false
        lifecycleVersion &+= 1
        lock.unlock()
    }

    public func probeNow() {
        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        let lifecycle = lifecycleVersion
        nextProbeSeq &+= 1
        let seq = nextProbeSeq
        let snapshotVersions = targetVersions
        lock.unlock()

        var probed: [SwitchTarget: Bool] = [:]
        for target in SwitchTarget.allCases {
            probed[target] = probeBundleInstalled(target.bundleID)
        }

        var changed = false
        lock.lock()
        if started, lifecycle == lifecycleVersion, seq > appliedProbeSeq {
            appliedProbeSeq = seq
            var next = state
            for target in SwitchTarget.allCases {
                if targetVersions[target] == snapshotVersions[target] {
                    next.installed[target] = probed[target]
                }
            }
            if state != next {
                state = next
                stateVersion &+= 1
                changed = true
            }
        }
        lock.unlock()
        if changed {
            notifyLatest()
        }
    }

    public func markNotInstalled(_ target: SwitchTarget) {
        var changed = false
        lock.lock()
        targetVersions[target, default: 0] &+= 1
        if state.installed[target] != false {
            state.installed[target] = false
            stateVersion &+= 1
            changed = true
        }
        lock.unlock()
        if changed {
            notifyLatest()
        }
    }

    private func notifyLatest() {
        lock.lock()
        if drainingNotifications {
            lock.unlock()
            return
        }
        drainingNotifications = true
        while true {
            guard stateVersion > lastNotifiedVersion else {
                drainingNotifications = false
                lock.unlock()
                return
            }
            let snapshot = state
            let onChange = self.onChange
            lastNotifiedVersion = stateVersion
            lock.unlock()
            onChange(snapshot)
            lock.lock()
        }
    }
}
