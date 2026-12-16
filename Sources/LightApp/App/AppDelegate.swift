import AppKit
import LightCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let windows: FloatingWindows
    private let menu: StatusMenuController
    private let smokeLogin: SmokeLogin?

    init(smokeUI: Bool) {
        let runtime = AppRuntime(configuration: RuntimeConfiguration(smokeTest: smokeUI))
        let windows = FloatingWindows(vm: LightViewModel(runtime: runtime))
        let login = smokeUI ? SmokeLogin() : nil
        self.windows = windows
        self.menu = StatusMenuController(windows: windows, loginItem: login?.binding ?? LoginItem())
        self.smokeLogin = login
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        windows.start()
        menu.start()
        if smokeLogin != nil { SmokeTest.reportStatus(of: windows.vm.runtime) }
        windows.vm.runtime.start()
        if let smokeLogin {
            smokeLogin.check(menu)
            windows.runSmokeSelfCheck()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        menu.stop()
        windows.stop()
        windows.vm.stopServices()
    }
}
