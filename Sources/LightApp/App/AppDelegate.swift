import AppKit
import LightCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let windows: FloatingWindows
    private let menu: StatusMenuController
    private let smokeLogin: SmokeLogin?

    override init() {
        let smoke = CommandLine.arguments.contains("--smoke-test")
        let runtime = AppRuntime(configuration: RuntimeConfiguration(smokeTest: smoke))
        let windows = FloatingWindows(vm: LightViewModel(runtime: runtime))
        let login = smoke ? SmokeLogin() : nil
        self.windows = windows
        self.menu = StatusMenuController(windows: windows, loginItem: login?.binding ?? LoginItem())
        self.smokeLogin = login
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        windows.start()
        menu.start()
        if smokeLogin != nil { windows.installSmokeReporter() }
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
