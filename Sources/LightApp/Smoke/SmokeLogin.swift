import AppKit
import ServiceManagement

/// Exercise the real menu without reading or mutating the user's login items.
@MainActor final class SmokeLogin {
    private var status = SMAppService.Status.notRegistered
    private var openedSettings = false

    var binding: LoginItem {
        LoginItem(status: { self.status }, register: { self.status = .enabled },
                  unregister: { self.status = .notRegistered }, openSettings: { self.openedSettings = true })
    }

    func check(_ controller: StatusMenuController) {
        guard let menu = controller.menu, let item = menu.item(withTitle: "开机启动"),
              let action = item.action, action == #selector(StatusMenuController.toggleLaunchAtLogin),
              item.target === controller else { fatalError("Login menu item missing") }
        menu.update()
        precondition(item.state == .off)
        NSApp.sendAction(action, to: item.target, from: item)
        menu.update()
        precondition(item.state == .on)
        NSApp.sendAction(action, to: item.target, from: item)
        menu.update()
        precondition(item.state == .off && !openedSettings)
        status = .requiresApproval
        menu.update()
        NSApp.sendAction(action, to: item.target, from: item)
        precondition(item.state == .off && openedSettings && status == .requiresApproval)
    }
}
