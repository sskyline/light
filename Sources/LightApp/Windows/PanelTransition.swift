import AppKit

/// Keep the edge next to the capsule fixed during a page change.
@MainActor final class PanelTransition {
    private var target: CGRect?
    private var task: Task<Void, Never>?
    var isRunning: Bool { task != nil }

    func cancel() {
        task?.cancel()
        task = nil
        target = nil
    }

    func resize(_ panel: NSPanel, to frame: CGRect, above: Bool, pageChanged: Bool) {
        if isRunning && target == frame { return }
        let animate = pageChanged || isRunning
        cancel()
        let start = panel.frame
        guard start != frame else { return }
        let fixedEdge = above ? start.minY == frame.minY : start.maxY == frame.maxY
        guard animate, panel.isVisible, fixedEdge,
              start.minX == frame.minX, start.width == frame.width,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.setFrame(frame, display: true)
            return
        }

        target = frame
        let began = ProcessInfo.processInfo.systemUptime
        let fps = max(60, min(120, panel.screen?.maximumFramesPerSecond ?? 60))
        task = Task { @MainActor [weak self, weak panel] in
            while !Task.isCancelled, let panel {
                let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / 0.15)
                let eased = t * t * (3 - 2 * t)
                var next = frame
                if t < 1 {
                    next.size.height = (start.height + (frame.height - start.height) * eased).rounded()
                    if !above { next.origin.y = frame.maxY - next.height }
                }
                if panel.frame != next { panel.setFrame(next, display: true) }
                if t >= 1 {
                    self?.task = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(1000 / fps))
            }
        }
    }
}
