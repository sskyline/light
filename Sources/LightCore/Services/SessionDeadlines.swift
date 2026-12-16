import Foundation

/// StateStore owns this on its serial queue. Keep one entry per session and one dispatch timer
/// for the whole store. A frequent tool update replaces a number, never a queued closure.
final class SessionDeadlines {
    private let timer: DispatchSourceTimer
    private var deadlines: [String: TimeInterval] = [:]
    private(set) var wakeTime: TimeInterval?
    var count: Int { deadlines.count }

    init(queue: DispatchQueue, onWake: @escaping @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler(handler: onWake)
        timer.activate()
    }

    deinit { timer.cancel() }

    func set(_ deadline: TimeInterval?, for key: String) {
        if let deadline, deadline.isFinite {
            deadlines[key] = deadline
            // Leave an earlier wake in place when activity postpones an expiry.
            // At that wake due(at:) will recheck the actual deadline.
            if wakeTime == nil || deadline < (wakeTime ?? .infinity) { arm(deadline) }
        } else {
            deadlines.removeValue(forKey: key)
            if deadlines.isEmpty && wakeTime != nil { arm(nil) }
        }
    }

    func due(at uptime: TimeInterval) -> [String] {
        var due: [String] = []
        var next: TimeInterval?
        for (key, deadline) in deadlines {
            if deadline <= uptime { due.append(key) }
            else { next = min(next ?? deadline, deadline) }
        }
        for key in due { deadlines.removeValue(forKey: key) }
        arm(next)
        return due
    }

    private func arm(_ time: TimeInterval?) {
        wakeTime = time
        guard let time else {
            timer.schedule(deadline: .distantFuture)
            return
        }
        let delay = max(0, time - ProcessInfo.processInfo.systemUptime)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(5))
    }
}
