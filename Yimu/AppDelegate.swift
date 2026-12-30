// 译幕 iOS App —— 入口
// 浏览器只用来找视频地址；真正的播放由 AVPlayerLayer 自己画，系统播放器不参与。
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let nav = UINavigationController(rootViewController: BrowserViewController())
        nav.navigationBar.isTranslucent = false
        window.rootViewController = nav
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}
