import AppKit
import SwiftUI

enum CapsuleDragEvent {
    case began(at: CGPoint)
    case moved(to: CGPoint)
    case ended
}

struct CapsuleHoverArea: NSViewRepresentable {
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> CapsuleHoverView {
        let view = CapsuleHoverView()
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: CapsuleHoverView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
    }
}

final class CapsuleHoverView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

}

/// AppKit delays delivering the press to SwiftUI until it knows the gesture is a click.
/// A drag consumes its entire sequence, including its initial mouse-down.
final class CapsuleDragRecognizer: NSGestureRecognizer {
    var onDrag: ((CapsuleDragEvent) -> Void)?
    private var start: CGPoint?
    private var dragging = false

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        start = event.window?.convertPoint(toScreen: event.locationInWindow)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        guard let start, let window = event.window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        if !dragging {
            guard hypot(point.x - start.x, point.y - start.y) >= 5 else { return }
            state = .began
            guard state == .began else { return }
            dragging = true
            onDrag?(.began(at: start))
        } else {
            state = .changed
        }
        onDrag?(.moved(to: point))
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        state = dragging ? .ended : .failed
    }

    override func reset() {
        super.reset()
        start = nil
        if dragging {
            dragging = false
            onDrag?(.ended)
        }
    }
}
