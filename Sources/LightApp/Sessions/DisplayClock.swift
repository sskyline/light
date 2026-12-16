import Foundation
import LightCore
import Observation

/// Rows borrow this clock. Only views that actually render time read the observed dates.
@MainActor @Observable
final class DisplayClock {
    var now = Date()
    private(set) var idleNow = Date()
    @ObservationIgnored private var timer: Timer?

    func update(for list: SessionList, sessionsVisible: Bool, showIdle: Bool) {
        guard let interval = list.clockInterval(sessionsVisible: sessionsVisible, showIdle: showIdle) else {
            stop()
            return
        }
        guard timer?.timeInterval != interval else { return }
        stop()
        now = Date()
        idleNow = now
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        now = Date()
        if abs(now.timeIntervalSince(idleNow)) >= 29 { idleNow = now }
    }
}
