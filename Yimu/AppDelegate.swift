// 译幕 iOS App —— 入口
// 浏览器负责放画面和显示字幕；音频从页面里收（2.8），
// 或者从视频直链里读（兜底），都不需要系统播放器参与。
import UIKit
import AVFoundation

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        prepareAudio()
        let window = UIWindow(frame: UIScreen.main.bounds)
        let nav = UINavigationController(rootViewController: BrowserViewController())
        nav.navigationBar.isTranslucent = false
        window.rootViewController = nav
        window.makeKeyAndVisible()
        self.window = window
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(prepareAudio),
                                               name: UIApplication.didBecomeActiveNotification,
                                               object: nil)
        return true
    }

    /// 音频会话用 .playback：手机侧边的静音开关不会掐掉视频的声音，
    /// 否则页面里收音会收到一片静音。
    @objc private func prepareAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }
}
