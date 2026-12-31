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
        // RA2GameViewController reports any directory creation errors in its UI.
        _ = RA2Assets.prepareDirectories()
        let win = UIWindow(frame: UIScreen.main.bounds)
        // host/port from UserDefaults, token from Keychain (migrates any legacy
        // UserDefaults token and deletes it).
        let settings = RA2BridgeSettings.load()

        let vc = RA2GameViewController(
            bridgeHost: settings.host,
            bridgePort: settings.port,
            token: settings.token,
            useHTTPS: settings.useHTTPS
        )
        gameViewController = vc
        win.rootViewController = vc
        win.makeKeyAndVisible()
        window = win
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
        gameViewController?.shutdownForTermination()
    }
}
