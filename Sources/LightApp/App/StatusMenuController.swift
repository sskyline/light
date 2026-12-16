import AppKit
import ServiceManagement

struct LoginItem {
    var status: () -> SMAppService.Status = { SMAppService.mainApp.status }
    var register: () throws -> Void = { try SMAppService.mainApp.register() }
    var unregister: () throws -> Void = { try SMAppService.mainApp.unregister() }
    var openSettings: () -> Void = { SMAppService.openSystemSettingsLoginItems() }
}

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private let windows: FloatingWindows
    private let loginItem: LoginItem
    private var menuLocation = CGPoint.zero
    private var tray: NSStatusItem?
    var menu: NSMenu? { tray?.menu }

    init(windows: FloatingWindows, loginItem: LoginItem) {
        self.windows = windows
        self.loginItem = loginItem
    }

    func stop() {
        windows.onDisplayChanged = nil
        if let tray { NSStatusBar.system.removeStatusItem(tray) }
        tray = nil
    }

    func start() {
        windows.onDisplayChanged = { [weak self] in self?.rebuildMenu() }
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        tray = statusItem
        if let resources = Bundle.main.resourceURL {
            let tiff = resources.appendingPathComponent("tray.tiff")
            let png = resources.appendingPathComponent("tray.png")
            let image = NSImage(contentsOf: tiff) ?? NSImage(contentsOf: png)
            if let image {
                image.isTemplate = true
                image.size = NSSize(width: 20, height: 20)
                statusItem.button?.image = image
            }
        }
        if statusItem.button?.image == nil {
            statusItem.button?.image = NSImage(systemSymbolName: "capsule.fill", accessibilityDescription: "Light")
        }
        statusItem.button?.setAccessibilityLabel("Light")
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        let displays = NSScreen.screens
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        menu.addItem(withTitle: "Light \(version)", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: windows.capsulePanel.isVisible ? "隐藏胶囊" : "显示胶囊", action: #selector(toggleCapsuleVisibility), keyEquivalent: "").target = self
        menu.addItem(withTitle: "重置胶囊位置", action: #selector(centerCapsule), keyEquivalent: "").target = self

        if displays.count > 1 {
            let screensMenu = NSMenu()
            for (index, screen) in displays.enumerated() {
                let item = screensMenu.addItem(withTitle: "\(index + 1) · \(screen.localizedName)", action: #selector(chooseDisplay(_:)), keyEquivalent: "")
                item.target = self
                let id = screen.lightDisplayID
                item.representedObject = id.map { NSNumber(value: $0) }
                item.state = (id != nil && id == windows.selectedDisplayID) ? .on : .off
            }
            menu.addItem(withTitle: "移动到显示器", action: nil, keyEquivalent: "").submenu = screensMenu
        }

        menu.addItem(.separator())
        let login = menu.addItem(withTitle: "开机启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.toolTip = "登录 macOS 后自动启动 Light"
        menu.addItem(withTitle: "连接与诊断…", action: #selector(showDiagnostics), keyEquivalent: "").target = self
        menu.addItem(withTitle: "退出 Light", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        tray?.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuLocation = NSEvent.mouseLocation
    }

    // macOS owns the preference. It may change in System Settings while Light is running.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleLaunchAtLogin) {
            let status = loginItem.status()
            item.state = status == .enabled ? .on : .off
            item.title = status == .requiresApproval ? "开机启动（需系统批准）…" : "开机启动"
        }
        return true
    }

    @objc func toggleLaunchAtLogin() {
        do {
            switch loginItem.status() {
            case .enabled:
                try loginItem.unregister()
            case .requiresApproval:
                loginItem.openSettings()
            default:
                try loginItem.register()
                if loginItem.status() == .requiresApproval { loginItem.openSettings() }
            }
        } catch {
            if loginItem.status() == .requiresApproval {
                loginItem.openSettings()
                return
            }
            let alert = NSAlert()
            alert.messageText = "无法更改开机启动设置"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "打开登录项设置")
            alert.addButton(withTitle: "取消")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { loginItem.openSettings() }
        }
    }

    @objc private func toggleCapsuleVisibility() {
        windows.toggleCapsuleVisibility()
        rebuildMenu()
    }

    @objc private func showDiagnostics() {
        windows.showDiagnostics()
        rebuildMenu()
    }

    @objc private func centerCapsule() {
        guard let screen = windows.screen(at: menuLocation) else { return }
        windows.capsulePanel.orderFrontRegardless()
        windows.move(to: screen)
    }

    @objc private func chooseDisplay(_ item: NSMenuItem) {
        guard let id = (item.representedObject as? NSNumber)?.intValue,
              let screen = NSScreen.screens.first(where: { $0.lightDisplayID == id })
        else { return }
        windows.move(to: screen)
    }
}
