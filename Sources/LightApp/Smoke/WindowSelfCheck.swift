import AppKit
import LightCore
import SwiftUI

extension FloatingWindows {
    func installSmokeReporter() {
        let runtime = vm.runtime
        let original = runtime.onStatus
        runtime.onStatus = { [weak runtime] status in
            original?(status)
            if let port = runtime?.listeningPort {
                FileHandle.standardOutput.write(Data("LIGHT_TEST_PORT=\(port)\n".utf8))
            } else if status.readOnly {
                FileHandle.standardOutput.write(Data("LIGHT_TEST_READ_ONLY=1\n".utf8))
            }
        }
    }

    private func postSmokeMouse(_ type: NSEvent.EventType, at location: CGPoint, in panel: NSWindow? = nil) {
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: (panel ?? capsulePanel).windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            fatalError("Could not create smoke-test mouse event")
        }
        NSApp.postEvent(event, atStart: false)
    }

    private func smokeButton(_ id: String, in node: AnyObject) -> AnyObject? {
        if node.accessibilityIdentifier?() == id { return node }
        for child in node.accessibilityChildren?() ?? [] {
            if let button = smokeButton(id, in: child as AnyObject) { return button }
        }
        return nil
    }

    private func pressSmokeLabel(_ id: String, in panel: NSWindow) async {
        guard let view = panel.contentView, let frame = smokeButton(id, in: panel)?.accessibilityFrame?() else {
            fatalError("Smoke button missing: \(id)")
        }
        let rect = panel.convertFromScreen(frame)
        let point = CGPoint(x: rect.midX, y: rect.midY)
        // Sample the label at the leading edge, clear of timers and disclosure arrows.
        let label = view.convert(rect, from: nil)
        let sample = CGRect(x: label.minX, y: label.minY, width: min(48, label.width), height: label.height)
        @MainActor func peakBrightness() -> CGFloat {
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: sample) else { fatalError("Smoke bitmap missing") }
            view.cacheDisplay(in: sample, to: bitmap)
            var peak: CGFloat = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        peak = max(peak, color.brightnessComponent * color.alphaComponent)
                    }
                }
            }
            return peak
        }
        let before = peakBrightness()
        postSmokeMouse(.leftMouseDown, at: point, in: panel)
        try? await Task.sleep(for: .milliseconds(90))
        let pressed = peakBrightness()
        postSmokeMouse(.leftMouseUp, at: point, in: panel)
        guard before > 0.5, abs(before - pressed) < 0.03 else {
            fatalError("Smoke label brightness changed for \(id): \(before) -> \(pressed)")
        }
    }

    func runSmokeSelfCheck() {
        Task { @MainActor in
            @MainActor func waitFor(_ description: String, _ ready: () -> Bool) async {
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(2)
                while !ready() {
                    guard clock.now < deadline else {
                        fputs("Smoke test failed: \(description), capsule \(capsulePanel.frame.size)\n", stderr)
                        exit(1)
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }

            // A query for our own windows makes SwiftUI materialize its accessibility tree.
            var windows: CFTypeRef?
            let ownApp = AXUIElementCreateApplication(getpid())
            guard AXUIElementCopyAttributeValue(ownApp, kAXWindowsAttribute as CFString, &windows) == .success else {
                fputs("Smoke test failed: could not query the test app's own windows\n", stderr)
                exit(1)
            }
            await waitFor("idle capsule") { capsulePanel.isVisible && capsulePanel.frame.width == 56 }
            let initialOrigin = capsulePanel.frame.origin
            let center = CGPoint(x: capsulePanel.frame.width / 2, y: capsulePanel.frame.height / 2)
            postSmokeMouse(.leftMouseDown, at: center)
            postSmokeMouse(.leftMouseDragged, at: CGPoint(x: center.x + 12, y: center.y))
            postSmokeMouse(.leftMouseDragged, at: CGPoint(x: center.x + 14, y: center.y))
            postSmokeMouse(.leftMouseUp, at: center)
            await waitFor("capsule drag moves and releases without opening a panel") {
                abs(capsulePanel.frame.minX - initialOrigin.x - 26) < 1 &&
                dragOffset == nil && !vm.isDraggingCapsule && !vm.isPanelOpen
            }
            postSmokeMouse(.leftMouseDown, at: center)
            postSmokeMouse(.leftMouseUp, at: center)
            await waitFor("normal capsule click after dragging") { vm.isPanelOpen }
            guard let pagePanel = dropdownPanel else { fatalError("Smoke panel missing") }
            @MainActor func checkPageResize(to height: CGFloat) async {
                let start = pagePanel.frame.height
                let expectedEdge = panelAboveCapsule ? pagePanel.frame.minY : pagePanel.frame.maxY
                var sawIntermediate = false
                await waitFor("page reaches height \(height)") {
                    let frame = pagePanel.frame
                    let edge = panelAboveCapsule ? frame.minY : frame.maxY
                    guard abs(edge - expectedEdge) < 1 else { fatalError("Page resize moved the capsule-facing edge") }
                    if min(start, height) < frame.height && frame.height < max(start, height) {
                        sawIntermediate = true
                    }
                    return frame.height == height && !transition.isRunning
                }
                if abs(start - height) > 2 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !sawIntermediate {
                    fatalError("Page height changed without a transition")
                }
            }
            let savedAnchor = anchor
            guard let area = screen(at: anchor)?.visibleFrame else { fatalError("Smoke display missing") }
            for anchorY in [savedAnchor.y, area.minY + capsuleSize.height] {
                placeCapsule(at: CGPoint(x: savedAnchor.x, y: anchorY), in: area)
                let sessionsHeight = pagePanel.frame.height
                vm.openDiagnostics()
                await checkPageResize(to: min(452, currentPanelMaxHeight))
                vm.backFromDiagnostics()
                await checkPageResize(to: sessionsHeight)
            }
            vm.closePanel()
            placeCapsule(at: savedAnchor, in: area)
            await waitFor("panel closes after the click") { dropdownPanel == nil }
            let id = "smoke-capsule"
            vm.store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: id))
            await waitFor("Codex working label fits") { capsulePanel.frame.width > 110 }
            let singleWidth = capsulePanel.frame.width
            vm.clock.now = Date().addingTimeInterval(3 * 60 + 18)
            await waitFor("longer elapsed time fits") { capsulePanel.frame.width > singleWidth }
            try? await Task.sleep(for: .milliseconds(260))
            guard let view = capsulePanel.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                fatalError("Smoke capsule bitmap missing")
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            var left = bitmap.pixelsWide
            var right = -1
            // Measure the visible text, excluding the rounded border.
            for y in bitmap.pixelsHigh / 3 ..< 2 * bitmap.pixelsHigh / 3 {
                for x in bitmap.pixelsHigh / 4 ..< bitmap.pixelsWide - bitmap.pixelsHigh / 4 {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.redComponent > 0.65 {
                        left = min(left, x)
                        right = max(right, x)
                    }
                }
            }
            let rightMargin = bitmap.pixelsWide - 1 - right
            guard right >= left, abs(left - rightMargin) <= 3 else {
                fatalError("Uneven capsule text margins: \(left) and \(rightMargin) px")
            }
            vm.clock.now = Date()
            vm.store.ingest(RawIncomingEvent(agent: .claudeCode, type: .userPrompt, sessionId: id))
            await waitFor("two agent labels fit") { capsulePanel.frame.width > singleWidth + 65 }
            let twoAgentWidth = capsulePanel.frame.width
            vm.store.ingest(RawIncomingEvent(agent: .codex, type: .toolUse, sessionId: id,
                                             tool: "bash", message: "test command with details"))
            try? await Task.sleep(for: .milliseconds(260)) // Allow the capsule width transition to finish.
            let codexButton = CGPoint(x: twoAgentWidth - singleWidth / 2, y: capsulePanel.frame.height / 2)
            postSmokeMouse(.leftMouseDown, at: codexButton)
            postSmokeMouse(.leftMouseUp, at: codexButton)
            await waitFor("session list is visible") {
                guard let panel = dropdownPanel else { return false }
                return panel.isVisible && panel.frame.height > 100
            }
            guard let panel = dropdownPanel else { fatalError("Smoke panel missing") }
            await waitFor("tool activity group") { smokeButton("activity-group", in: panel) != nil }
            guard let codexKey = vm.expandedSessionKey,
                  let claudeKey = vm.list.active.first(where: { $0.agent == .claudeCode })?.key else {
                fatalError("Smoke sessions missing")
            }
            let codexHeight = panel.frame.height
            // Hold the old window height to inspect the frame before AppKit resizes.
            try? await Task.sleep(for: .milliseconds(260))
            @MainActor func headingY() -> CGFloat? {
                smokeButton("session-list-heading", in: panel)?.accessibilityFrame?().midY
            }
            guard let initialHeadingY = headingY() else { fatalError("Smoke heading missing") }
            let resumeResize = vm.onPanelContentChanged
            vm.onPanelContentChanged = nil
            _ = smokeButton("session-toggle-\(codexKey)", in: panel)?.accessibilityPerformPress?()
            await waitFor("collapse details before window resize") {
                vm.expandedSessionKey == nil && smokeButton("activity-group", in: panel) == nil
            }
            panel.contentView?.layoutSubtreeIfNeeded()
            guard let collapsedHeadingY = headingY(), abs(collapsedHeadingY - initialHeadingY) < 1,
                  panel.frame.height == codexHeight else {
                fatalError("Session heading moved before the window resized: \(initialHeadingY) -> \(String(describing: headingY()))")
            }
            vm.onPanelContentChanged = resumeResize
            _ = smokeButton("session-toggle-\(claudeKey)", in: panel)?.accessibilityPerformPress?()
            resumeResize?()
            await waitFor("switch to shorter session details") {
                vm.expandedSessionKey == claudeKey && dropdownPanel === panel && panel.isVisible &&
                panel.frame.height < codexHeight && smokeButton("activity-group", in: panel) == nil
            }
            _ = smokeButton("session-toggle-\(codexKey)", in: panel)?.accessibilityPerformPress?()
            await waitFor("restore longer session details") {
                dropdownPanel === panel && panel.isVisible && abs(panel.frame.height - codexHeight) < 1 &&
                smokeButton("activity-group", in: panel) != nil
            }
            await pressSmokeLabel("activity-group", in: panel)
            await waitFor("tool detail button") { smokeButton("tool-detail", in: panel) != nil }
            try? await Task.sleep(for: .milliseconds(220))
            let collapsedHeight = panel.frame.height
            await pressSmokeLabel("tool-detail", in: panel)
            await waitFor("tool detail grows its window") { panel.frame.height > collapsedHeight + 2 }
            _ = smokeButton("tool-detail", in: panel)?.accessibilityPerformPress?()
            await waitFor("tool detail shrinks its window") { abs(panel.frame.height - collapsedHeight) < 1 }
            try? await Task.sleep(for: .milliseconds(350))
            vm.closePanel()
            vm.openDiagnostics()
            guard let reopened = dropdownPanel, reopened.isVisible, !reopened.ignoresMouseEvents,
                  vm.showingDiagnostics else {
                fputs("Smoke test failed: reopen, visible=\(dropdownPanel?.isVisible == true), open=\(vm.isPanelOpen), diagnostics=\(vm.showingDiagnostics)\n", stderr)
                exit(1)
            }
            await pressSmokeLabel("refresh-diagnostics", in: reopened)
            await Task.yield()
            vm.closePanel()
            await waitFor("closing releases the panel") { dropdownPanel == nil }
            vm.store.ingest(RawIncomingEvent(agent: .codex, type: .sessionEnd, sessionId: id))
            vm.store.ingest(RawIncomingEvent(agent: .claudeCode, type: .sessionEnd, sessionId: id))
            await waitFor("capsule shrinks after sessions end") { capsulePanel.frame.width == 56 }
            if let root = vm.runtime.configuration.environment["LIGHT_TEST_GROUP_PARENT"], let child = vm.runtime.configuration.environment["LIGHT_TEST_GROUP_CHILD"] {
                let rootKey = "antigravity::" + root
                let childKey = "antigravity::" + child
                var countedSeparately = false
                let observation = vm.runtime.onSnapshot
                vm.runtime.onSnapshot = { [weak model = self.vm] snapshot in
                    observation?(snapshot)
                    let keys = model?.list.groups.map(\.id) ?? []
                    if keys.contains(rootKey) && keys.contains(childKey) { countedSeparately = true }
                }
                vm.store.ingest(RawIncomingEvent(agent: .antigravity, type: .userPrompt, sessionId: root,
                                                 timestamp: ISO8601Date.string(from: Date().addingTimeInterval(-10))))
                vm.store.ingest(RawIncomingEvent(agent: .antigravity, type: .userPrompt, sessionId: child))
                await waitFor("Antigravity capsule groups follow-ups before opening the panel") {
                    guard !vm.isPanelOpen, let family = vm.list.groups.first(where: { $0.id == rootKey }) else { return false }
                    return family.children.map(\.key) == [childKey] && vm.list.activeByAgent[.antigravity]?.map(\.key) == [childKey]
                }
                vm.runtime.onSnapshot = observation
                precondition(!countedSeparately, "Capsule briefly counted the follow-up twice")
                vm.clickCapsule(agent: .antigravity)
                vm.selection = .selected(rootKey)
                vm.clickCapsule(agent: .antigravity)
                await waitFor("clicking the capsule closes an expanded parent row") { !vm.isPanelOpen }
                vm.store.ingest(RawIncomingEvent(agent: .antigravity, type: .sessionEnd, sessionId: child))
                vm.store.ingest(RawIncomingEvent(agent: .antigravity, type: .sessionEnd, sessionId: root))
            }
            if let codexRoot = vm.runtime.configuration.environment["LIGHT_TEST_CODEX_PARENT"],
               let codexChild = vm.runtime.configuration.environment["LIGHT_TEST_CODEX_CHILD"] {
                let rootKey = "codex::" + codexRoot
                let childKey = "codex::" + codexChild
                var countedCodexSeparately = false
                let codexObs = vm.runtime.onSnapshot
                vm.runtime.onSnapshot = { [weak model = self.vm] snapshot in
                    codexObs?(snapshot)
                    let keys = model?.list.groups.map(\.id) ?? []
                    if keys.contains(rootKey) && keys.contains(childKey) { countedCodexSeparately = true }
                }
                vm.store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: codexRoot, message: "Codex root"))
                vm.store.ingest(RawIncomingEvent(agent: .codex, type: .userPrompt, sessionId: codexChild, message: "Codex child"))
                await waitFor("Codex child thread adopted as subagent without counting separately") {
                    guard let rootSession = vm.list.visible.first(where: { $0.key == rootKey }) else { return false }
                    return rootSession.activeSubagentCount == 1 &&
                        rootSession.subagents?.first?.name == "Euler" &&
                        vm.list.activeByAgent[.codex]?.count == 1
                }
                vm.runtime.onSnapshot = codexObs
                precondition(!countedCodexSeparately, "Capsule briefly counted Codex subagent twice")

                // Open panel and verify subagents aggregate row is collapsed by default and expands cleanly.
                vm.selection = .selected(rootKey)
                vm.openPanel()
                await waitFor("subagents aggregate row visible") {
                    guard let p = dropdownPanel else { return false }
                    return p.isVisible && smokeButton("subagents-group", in: p) != nil
                }
                guard let subPanel = dropdownPanel else { fatalError("Smoke subagent panel missing") }
                try? await Task.sleep(for: .milliseconds(220))
                let subCollapsedHeight = subPanel.frame.height
                await pressSmokeLabel("subagents-group", in: subPanel)
                await waitFor("expanding subagents-group grows panel") {
                    subPanel.frame.height > subCollapsedHeight + 8
                }
                vm.closePanel()
                await waitFor("subagent panel closes") { dropdownPanel == nil }
                vm.store.ingest(RawIncomingEvent(agent: .codex, type: .sessionEnd, sessionId: codexRoot))
                await waitFor("capsule shrinks after Codex subagent test") { capsulePanel.frame.width == 56 }
            }
            FileHandle.standardOutput.write(Data("LIGHT_SMOKE_WIDTHS=56,\(singleWidth),\(twoAgentWidth),56\nLIGHT_SMOKE_UI_OK=1\n".utf8))
        }
    }
}
