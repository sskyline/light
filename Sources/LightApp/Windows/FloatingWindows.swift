import AppKit
import LightCore
import SwiftUI

@MainActor
final class FloatingWindows: NSObject, NSWindowDelegate {
    let vm: LightViewModel
    let capsulePanel = FloatingPanel(size: CGSize(width: 56, height: 36))
    let transition = PanelTransition()
    private(set) var capsuleSize = CGSize(width: 56, height: 36)
    private(set) var dropdownPanel: FloatingPanel?
    private(set) var panelAboveCapsule = false
    private(set) var selectedDisplayID: Int?
    private(set) var anchor = CGPoint.zero
    private(set) var dragOffset: CGPoint?
    private(set) var currentPanelMaxHeight: CGFloat = 452
    var onDisplayChanged: (() -> Void)?

    private let position: DisplayPosition
    private var dropdownHostingView: NSHostingView<ExpandPanelView>?
    private var displayedDiagnostics = false
    private var pendingResize: DispatchWorkItem?
    private var globalClickMonitor: Any?
    private var ignoreBlurUntil: Date
    private var currentPanelWidth: CGFloat = 384

    init(vm: LightViewModel) {
        self.vm = vm
        let smoke = vm.runtime.configuration.isSmokeTest
        position = DisplayPosition(defaults: smoke ? nil : .standard)
        ignoreBlurUntil = smoke ? .distantFuture : .distantPast
        super.init()
    }

    func start() {
        setupCapsulePanel()
        restorePosition()

        vm.onPanelOpenChanged = { [weak self] open in
            if open {
                self?.showDropdownPanel()
            } else {
                self?.hideDropdownPanel()
            }
        }
        vm.onPanelContentChanged = { [weak self] in
            self?.scheduleDropdownResize()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(displaysChanged),
                name: name,
                object: nil
            )
        }

        capsulePanel.orderFrontRegardless()
    }

    func stop() {
        vm.onPanelOpenChanged = nil
        vm.onPanelContentChanged = nil
        hideDropdownPanel()
        capsulePanel.orderOut(nil)
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Capsule Panel

    private func setupCapsulePanel() {
        let capsuleView = CapsuleView(
            vm: vm,
            onSizeChanged: { [weak self] size in self?.updateCapsuleSize(size) }
        )
        let hosting = CapsuleHostingView(rootView: capsuleView)
        hosting.sizingOptions = []
        let drag = CapsuleDragRecognizer(target: nil, action: nil)
        drag.delaysPrimaryMouseButtonEvents = true
        drag.onDrag = { [weak self] event in self?.handleCapsuleDrag(event) }
        hosting.addGestureRecognizer(drag)

        capsulePanel.delegate = self
        capsulePanel.onEscape = { [weak self] in self?.vm.closePanel() }
        capsulePanel.contentView = hosting
    }

    private func updateCapsuleSize(_ measured: CGSize) {
        let size = CGSize(width: max(56, ceil(measured.width)), height: max(36, ceil(measured.height)))
        guard size != capsuleSize else { return }
        capsuleSize = size
        DispatchQueue.main.async { [weak self] in
            guard let self, let screen = self.screen(at: self.anchor) else { return }
            self.placeCapsule(in: screen.visibleFrame)
            if self.vm.isPanelOpen {
                self.repositionDropdownPanel()
            }
        }
    }

    func placeCapsule(at point: CGPoint, in area: CGRect) {
        anchor = point
        placeCapsule(in: area)
        if vm.isPanelOpen { repositionDropdownPanel() }
    }

    private func placeCapsule(in area: CGRect) {
        let placement = computeCapsulePlacement(anchor: anchor, area: area, capsuleSize: capsuleSize)
        anchor = placement.anchor
        if capsulePanel.frame != placement.frame {
            capsulePanel.setFrame(placement.frame, display: true)
        }
    }

    // MARK: - Dropdown Panel (on-demand)

    private func showDropdownPanel() {
        guard let screen = screen(at: anchor) else { return }
        let area = screen.visibleFrame
        let placement = computeCapsulePlacement(anchor: anchor, area: area, capsuleSize: capsuleSize)
        currentPanelMaxHeight = placement.layout.panelMaxHeight
        currentPanelWidth = placement.layout.panelWidth

        panelAboveCapsule = placement.layout.above
        displayedDiagnostics = vm.showingDiagnostics
        let hosting = NSHostingView(rootView: ExpandPanelView(
            isAboveCapsule: panelAboveCapsule,
            vm: vm,
            maxHeight: currentPanelMaxHeight,
            panelWidth: currentPanelWidth
        ))
        hosting.sizingOptions = [.intrinsicContentSize]
        dropdownHostingView = hosting

        let panel = FloatingPanel(size: CGSize(width: currentPanelWidth, height: 200))
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.vm.closePanel() }
        panel.contentView = hosting
        panel.animationBehavior = .none
        dropdownPanel = panel

        repositionDropdownPanel()
        panel.displayIfNeeded()
        panel.orderFrontRegardless()
        panel.makeKey()
        installGlobalClickMonitor()
    }

    private func hideDropdownPanel() {
        transition.cancel()
        pendingResize?.cancel()
        pendingResize = nil
        removeGlobalClickMonitor()
        dropdownPanel?.orderOut(nil)
        dropdownPanel = nil
        dropdownHostingView = nil
    }

    private func scheduleDropdownResize() {
        guard vm.isPanelOpen, pendingResize == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingResize = nil
            self?.repositionDropdownPanel()
        }
        pendingResize = work
        DispatchQueue.main.async(execute: work)
    }

    private func repositionDropdownPanel() {
        guard let panel = dropdownPanel, let hosting = dropdownHostingView,
              let screen = screen(at: anchor) else { return }
        let area = screen.visibleFrame
        let placement = computeCapsulePlacement(anchor: anchor, area: area, capsuleSize: capsuleSize)
        let newMaxHeight = placement.layout.panelMaxHeight
        let newWidth = placement.layout.panelWidth
        if newMaxHeight != currentPanelMaxHeight || newWidth != currentPanelWidth || panelAboveCapsule != placement.layout.above {
            panelAboveCapsule = placement.layout.above
            currentPanelMaxHeight = newMaxHeight
            currentPanelWidth = newWidth
            hosting.rootView = ExpandPanelView(
                isAboveCapsule: panelAboveCapsule,
                vm: vm,
                maxHeight: currentPanelMaxHeight,
                panelWidth: currentPanelWidth
            )
        }
        hosting.layoutSubtreeIfNeeded()
        let fit = hosting.intrinsicContentSize
        let desiredHeight = vm.showingDiagnostics ? min(452, currentPanelMaxHeight) : min(max(fit.height, 84), currentPanelMaxHeight)
        let dropdown = computeDropdownFrame(
            capsuleFrame: capsulePanel.frame,
            panelSize: CGSize(width: currentPanelWidth, height: desiredHeight),
            area: area,
            preferredAbove: placement.layout.above
        )
        let pageChanged = displayedDiagnostics != vm.showingDiagnostics
        displayedDiagnostics = vm.showingDiagnostics
        transition.resize(panel, to: dropdown.frame, above: dropdown.above, pageChanged: pageChanged)
    }

    private func installGlobalClickMonitor() {
        removeGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.vm.isPanelOpen else { return }
                guard Date() >= self.ignoreBlurUntil else { return }
                let mouse = NSEvent.mouseLocation
                if self.capsulePanel.frame.contains(mouse) { return }
                if let dp = self.dropdownPanel, dp.frame.contains(mouse) { return }
                self.vm.closePanel()
            }
        }
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard vm.isPanelOpen else { return }
        guard Date() >= ignoreBlurUntil else { return }
        // Keep panel open if focus moved between capsulePanel and dropdownPanel or an open NSMenu.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.vm.isPanelOpen else { return }
            let keyWin = NSApp.keyWindow
            if keyWin === self.capsulePanel || keyWin === self.dropdownPanel { return }
            let mouse = NSEvent.mouseLocation
            if self.capsulePanel.frame.contains(mouse) { return }
            if let dp = self.dropdownPanel, dp.frame.contains(mouse) { return }
            self.vm.closePanel()
        }
    }

    // MARK: - Dragging

    private func handleCapsuleDrag(_ event: CapsuleDragEvent) {
        switch event {
        case .began(let point):
            dragOffset = CGPoint(x: anchor.x - point.x, y: anchor.y - point.y)
            vm.isDraggingCapsule = true
            vm.closePanel()
        case .moved(let point):
            guard let offset = dragOffset, let screen = screen(at: point) else { return }
            placeCapsule(at: CGPoint(x: point.x + offset.x, y: point.y + offset.y), in: screen.visibleFrame)
        case .ended:
            vm.isDraggingCapsule = false
            guard dragOffset != nil else { return }
            dragOffset = nil
            if let screen = screen(at: anchor) {
                rememberPosition(on: screen)
            }
        }
    }

    // MARK: - Display commands

    func toggleCapsuleVisibility() {
        if capsulePanel.isVisible {
            vm.closePanel()
            capsulePanel.orderOut(nil)
        } else {
            capsulePanel.orderFrontRegardless()
        }
    }

    func showDiagnostics() {
        ignoreBlurUntil = Date().addingTimeInterval(0.35)
        capsulePanel.orderFrontRegardless()
        vm.openDiagnostics()
    }

    @objc private func displaysChanged() {
        if dragOffset == nil {
            restorePosition()
            if vm.isPanelOpen { repositionDropdownPanel() }
        }
        onDisplayChanged?()
    }

    func screen(at point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    func move(to screen: NSScreen) {
        let area = screen.visibleFrame
        placeCapsule(at: CGPoint(x: area.midX, y: area.maxY - 64), in: area)
        rememberPosition(on: screen)
    }

    private func rememberPosition(on screen: NSScreen) {
        selectedDisplayID = screen.lightDisplayID
        position.save(anchor: anchor, on: screen.lightDescriptor)
        onDisplayChanged?()
    }

    private func restorePosition() {
        let screens = NSScreen.screens
        let descriptors = screens.map(\.lightDescriptor)
        let saved = position.read()
        let mainID = NSScreen.main?.lightDisplayID
        guard let resolved = resolveDisplay(
            saved: saved,
            displays: descriptors,
            mouseLocation: NSEvent.mouseLocation,
            mainDisplayID: mainID
        ) else { return }

        selectedDisplayID = resolved.display.id
        let area = resolved.display.visibleFrame
        if resolved.matchedSaved, let saved {
            anchor = CGPoint(x: area.minX + saved.x, y: area.maxY - saved.top)
        } else {
            anchor = CGPoint(x: area.midX, y: area.maxY - 64)
        }
        placeCapsule(in: area)
    }
}
