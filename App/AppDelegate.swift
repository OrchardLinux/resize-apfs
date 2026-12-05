import UIKit

@UIApplicationMain
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private let model = AppModel()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        var frame = UIScreen.main.bounds
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["ORCHARD_LAYOUT_CHECK"] != nil {
            let pages: [(String, StorageAccess.Phase)] = [("access", .start), ("access-working", .getting), ("access-failed", .failed)]
            let dialogs = [("dialog-stop", DialogController(title: "Stop resizing?", message: "The current step finishes first. APFS keeps the size it has then and the partition stays 64 GB. You can continue or grow APFS back later.", action: "Stop", cancel: "Keep resizing") {}),
                           ("dialog-snapshot", DialogController(title: "Remove system snapshot?", message: "iOS then starts without it, as after checkra1n’s Install Cydia, and can shrink further. It can’t be brought back.", action: "Remove") {})]
            LayoutCheck.start { pages.flatMap { name, phase in
                LayoutCheck.problems(name) { _ in
                    let model = AppModel()
                    model.showAccessPage(phase)
                    let controller = RootViewController(model: model)
                    controller.loadViewIfNeeded()
                    return controller
                }
            } + dialogs.flatMap { name, dialog in LayoutCheck.problems(name) { _ in dialog } }}
            return true
        }
        // UI tests check the iPod touch's 320 × 568 pt layout, which current simulators lack.
        if ProcessInfo.processInfo.arguments.contains("--ipod-size") { frame = CGRect(x: 0, y: 0, width: 320, height: 568) }
        #endif
        let window = UIWindow(frame: frame)
        if #available(iOS 13, *) { window.overrideUserInterfaceStyle = .dark }
        window.backgroundColor = Theme.background
        window.tintColor = Theme.blue
        window.rootViewController = RootViewController(model: model)
        window.makeKeyAndVisible()
        self.window = window
        model.connect()
        return true
    }
    // As the SwiftUI app did on scene phases: poll while active, stop in the background.
    func applicationDidBecomeActive(_ application: UIApplication) { model.connect() }
    func applicationDidEnterBackground(_ application: UIApplication) { model.disconnectUI() }
}
