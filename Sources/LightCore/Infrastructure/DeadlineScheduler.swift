import Foundation

/// Confined to the owner's serial queue. One recyclable dispatch timer covers all keys.
/// Frequent changes replace a number instead of retaining a new queued closure.
final class DeadlineScheduler<Key: Hashable> {
    private let timer: DispatchSourceTimer
    private var deadlines: [Key: TimeInterval] = [:]
    private(set) var wakeTime: TimeInterval?
    var count: Int { deadlines.count }

    init(queue: DispatchQueue, onWake: @escaping @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler(handler: onWake)
        timer.activate()
    }

    deinit { timer.cancel() }

    func set(_ deadline: TimeInterval?, for key: Key) {
        if let deadline, deadline.isFinite {
            deadlines[key] = deadline
            // Leave an earlier wake in place when activity postpones an expiry.
            // At that wake due(at:) will recheck the actual deadline.
            if deadline < (wakeTime ?? .infinity) { arm(deadline) }
        } else {
            deadlines.removeValue(forKey: key)
            if deadlines.isEmpty && wakeTime != nil { arm(nil) }
        }
    }

    func clear() {
        deadlines.removeAll()
        arm(nil)
    }

    func due(at uptime: TimeInterval) -> [Key] {
        var due: [Key] = []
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
