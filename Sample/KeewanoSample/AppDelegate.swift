import KeewanoSDK
import UIKit

/// Demonstrates initializing the Keewano iOS SDK.
///
/// iOS has no supported hook that runs library code before the app delegate, so the sample makes one
/// call here. The configuration itself still comes from `Info.plist` (`KeewanoAPIKey` and friends),
/// so this is the only SDK boot code an integrating app needs.
@UIApplicationMain
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set)

        // Keeps this device's data out of production analytics. Do this in sample/QA builds only.
        // KeewanoSDK.markAsTestUser("ios-sample")

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UINavigationController(rootViewController: SampleViewController())
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    /// Deep links reach the app here, not the SDK, so the app forwards them (see
    /// `KeewanoSDK.reportDeepLink`).
    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        KeewanoSDK.reportDeepLink(url.absoluteString)
        return true
    }
}
