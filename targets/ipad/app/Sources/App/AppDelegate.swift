import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private weak var gameViewController: RA2GameViewController?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        RA2HostLog.start()
        _ = RA2Assets.prepareDirectories()
        RA2BridgeSettings.migrateLegacyTokenIfNeeded()

        let win = UIWindow(frame: UIScreen.main.bounds)
        let vc = RA2GameViewController()
        gameViewController = vc
        win.rootViewController = vc
        win.makeKeyAndVisible()
        window = win
        #if targetEnvironment(simulator)
        RA2SimulatorE2EDriver.shared.startIfConfigured(window: win, gameViewController: vc)
        #endif
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .landscape
    }

    func applicationWillResignActive(_ application: UIApplication) {
        RA2HostLog.log("app will resign active")
        ra2_input_set_app_active(false)
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        RA2HostLog.log("app did become active")
        ra2_input_set_app_active(true)
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        RA2HostLog.log("MEMORY WARNING")
    }

    func applicationWillTerminate(_ application: UIApplication) {
        RA2HostLog.log("app will terminate")
        #if targetEnvironment(simulator)
        RA2SimulatorE2EDriver.shared.stop()
        #endif
        gameViewController?.shutdownForTermination()
    }
}
