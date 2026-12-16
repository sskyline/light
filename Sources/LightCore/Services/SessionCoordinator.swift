import Foundation

/// Schedules reads on behalf of the store even when no UI is attached.
/// The injected serial queue owns the plan, the next wake-up and the active request.
final class SessionCoordinator: @unchecked Sendable {
    private let queue: DispatchQueue
    private let apply: @Sendable ([SessionInput]) -> Void
    private let reader: any MetadataReading
    private var metadata = SessionMetadataService()
    private var wakeup: (at: DispatchTime, work: DispatchWorkItem)?
    private var visibilityTimeout: DispatchWorkItem?
    private var job: Task<Void, Never>?
    private var stopped = false

    var values: [String: SessionMetadata] { metadata.values }

    init(queue: DispatchQueue, reader: any MetadataReading, apply: @escaping @Sendable ([SessionInput]) -> Void) {
        self.queue = queue
        self.reader = reader
        self.apply = apply
    }

    func observe(_ changes: SessionChanges, sessions: [String: SessionRecord]) {
        var dirty = !changes.removed.isEmpty
        for key in changes.removed { metadata.remove(key) }
        for key in changes.touched {
            if let session = sessions[key], metadata.observe(session) { dirty = true }
        }
        guard dirty else { return }
        updateVisibilityTimeout()
        schedule(after: 0.015)
    }

    private func updateVisibilityTimeout() {
        guard metadata.values.values.contains(where: { $0.relationship == .pending }) else {
            visibilityTimeout?.cancel()
            visibilityTimeout = nil
            return
        }
        guard visibilityTimeout == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.visibilityTimeout = nil
            if self.metadata.revealPending() { self.apply([]) }
        }
        visibilityTimeout = item
        queue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func showTitles(_ visible: Bool) {
        metadata.showTitles(visible, at: Date())
        schedule(after: 0)
    }

    func stop() {
        stopped = true
        wakeup?.work.cancel()
        wakeup = nil
        visibilityTimeout?.cancel()
        visibilityTimeout = nil
        job?.cancel()
        job = nil
    }

    private func schedule(after delay: TimeInterval) {
        guard !stopped, job == nil else { return }
        let when = DispatchTime.now() + max(0, delay)
        if let wakeup, wakeup.at <= when { return }
        wakeup?.work.cancel()
        let item = DispatchWorkItem { [weak self] in self?.startNextBatch() }
        wakeup = (when, item)
        queue.asyncAfter(deadline: when, execute: item)
    }

    private func startNextBatch() {
        guard !stopped, job == nil else { return }
        wakeup = nil
        let now = Date()
        let (batch, retryAt) = metadata.plan(at: now)
        guard !batch.isEmpty else {
            if let retryAt { schedule(after: retryAt.timeIntervalSince(now)) }
            return
        }
        job = Task.detached(priority: .utility) { [weak self, reader, queue] in
            let results = await reader.read(batch)
            guard !Task.isCancelled else { return }
            queue.async { [weak self] in
                guard let self, !self.stopped else { return }
                let update = self.metadata.complete(batch, with: results, at: Date())
                self.updateVisibilityTimeout()
                if update.changed || !update.actions.isEmpty { self.apply(update.actions) }
                self.job = nil
                self.startNextBatch()
            }
        }
    }
}
