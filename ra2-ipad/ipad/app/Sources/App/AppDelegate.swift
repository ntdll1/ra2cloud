import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let win = UIWindow(frame: UIScreen.main.bounds)
        let host = UserDefaults.standard.string(forKey: "ra2_bridge_host") ?? "127.0.0.1"
        let port = Int32(UserDefaults.standard.integer(forKey: "ra2_bridge_port"))
        let token = UserDefaults.standard.string(forKey: "ra2_bridge_token") ?? ""

        let vc = RA2GameViewController(
            bridgeHost: host,
            bridgePort: port > 0 ? port : 18080,
            token: token
        )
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
}
