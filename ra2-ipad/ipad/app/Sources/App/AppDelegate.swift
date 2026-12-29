import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private weak var gameViewController: RA2GameViewController?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // RA2GameViewController reports any directory creation errors in its UI.
        _ = RA2Assets.prepareDirectories()
        let win = UIWindow(frame: UIScreen.main.bounds)
        // host/port from UserDefaults, token from Keychain (migrates any legacy
        // UserDefaults token and deletes it).
        let settings = RA2BridgeSettings.load()

        let vc = RA2GameViewController(
            bridgeHost: settings.host,
            bridgePort: settings.port,
            token: settings.token
        )
        gameViewController = vc
        win.rootViewController = vc
        win.makeKeyAndVisible()
        window = win
        return true
    }

    func applicationWillResignActive(_ application: UIApplication) {
        ra2_input_set_app_active(false)
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        ra2_input_set_app_active(true)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        gameViewController?.shutdownForTermination()
    }
}
