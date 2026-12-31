// 译幕 App 的浏览器：像 WatchTranslate 那样，在原网页的视频上叠加翻译字幕。
//
// 两条取音轨的路子：
//   A 页面内收音（主路）：页面里的 video 正在播，用 Web Audio 把正在播的
//     音频取出来交回原生。2.9 起绝不碰正在播的那个元素（跨域数据一接上去，
//     WebKit 就把它静音），改用「影子 video」，正片的声音不受任何影响。
//   B 原生下载（兜底）：用 URLSession 把视频文件拉下来自己解码音轨。
//     防盗链的站只能这样，而且能拿到确切的 HTTP 状态码，好排查。
import UIKit
import AVFoundation
import AVKit
import WebKit

@MainActor
final class BrowserViewController: UIViewController {

    private let webView: WKWebView
    private let addressField = UITextField()
    private let statusLabel = UILabel()
    private let overlayScript: String
    private let bridge = TapBridge()

    // 原生字幕条：页面里那层盖万一没画出来，这里还有一份，保证看得到字
    private let captionBox = UIView()
    private let captionZh = UILabel()
    private let captionSrc = UILabel()
    private var captionStack: UIStackView?

    // 全屏：自己拼，不交给系统播放器。
    // 系统播放器一接管，整个 App 都被盖住，原生字幕条也就跟着没了。
    private weak var topStack: UIStackView?
    private var isFullscreen = false
    private let fsExitButton = UIButton(type: .system)

    // 译幕自己的播放器（照 WatchTranslate 的路子：字幕是播放器的一部分）
    private var playerVC: YimuPlayerViewController?
    private var currentEntry: LibraryEntry?
    private var playerTime: Double?
    private let playerButton = UIButton(type: .system)

    private var worker: Task<Void, Never>?
    private var workerToken = 0
    private var cues: [Caption] = []
    private var preparedUntil: Double = 0
    private var language = "en"
    private var translating = false

    // 2.21：字幕刷新用的常驻定时器。
    // 以前这个循环挂在 run() 里、还要求 translating 为真，
    // 预译一结束它就退出 —— 全屏之后字幕冻在最后一句，
    // 手机横过来字幕条还停在竖屏坐标，跑到屏幕外就看不见了。
    private var captionTimer: Timer?
    private var captionPlacing = false

    // 页面内收音的流水线
    private var tapMode = false
    private var tapQueue: [(pcm: Data, time: Double)] = []
    private var tapBusy = false
    private var tapSent = 0
    private var tapGotSound = false
    private var tapLastSound = Date()
    private var tapWait: CheckedContinuation<String, Never>?
    private var tapPendingState: String?
    private var tapCors: [String: Any] = [:]
    private var tapRoute = ""
    private var tapWhy = ""
    private var tapDiag: [String: Any] = [:]
    // 2.25：页面诊断常驻推送用的时间戳
    private var lastPageDiag = Date()
    private var downloadBytes: Int64 = 0
    private var downloadDecodeUntil: Double = -1

    // 段式处理（照 WatchTranslate 的 part）：
    // 每段 30 秒，处理完按段缓存；播放头永远追着「当前段 + 后面几段」跑。
    // 2.16：缓存搬进 SegmentEngine，并且落盘（退出 App 也能接着做）。
    private let engine = SegmentEngine()
    private var tapCues: [Caption] = []

    // 2.16：预译全片（WatchTranslate 的 "Translate all subtitles in advance"）
    private var pretranslateMode = false
    private var pretranslateTotal = 0
    private var pretranslateWorker: Task<Void, Never>?

    init() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.websiteDataStore = .default()
        // 页面里的声音由我们自己管，别让系统静音开关把它掐掉
        config.mediaPlaybackRequiresUserAction = false
        let script = (Bundle.main.url(forResource: "yimu-overlay", withExtension: "js"))
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        overlayScript = script
        webView = WKWebView(frame: .zero, configuration: config)
        super.init(nibName: nil, bundle: nil)
        bridge.owner = self
        webView.configuration.userContentController.add(bridge, name: "yimu")
    }

    required init?(coder: NSCoder) { fatalError("不用") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "译幕"
        view.backgroundColor = UIColor(red: 0.05, green: 0.10, blue: 0.12, alpha: 1)
        // 2.9/2.10 遗留在临时目录里的下载文件，清掉，别白占手机空间
        LibraryPaths.cleanupTemp()

        if !overlayScript.isEmpty {
            let source = WKUserScript(source: overlayScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
            webView.configuration.userContentController.addUserScript(source)
        }

        let bar = UIView()
        bar.backgroundColor = UIColor(red: 0.09, green: 0.16, blue: 0.19, alpha: 1)
        addressField.placeholder = "输入视频网址"
        addressField.text = "https://"
        addressField.keyboardType = .URL
        addressField.autocapitalizationType = .none
        addressField.autocorrectionType = .no
        addressField.returnKeyType = .go
        addressField.textColor = .white
        addressField.font = UIFont.systemFont(ofSize: 15)
        addressField.delegate = self
        let go = UIButton(type: .system)
        go.setTitle("打开", for: .normal)
        go.setTitleColor(UIColor(red: 0.35, green: 0.89, blue: 0.76, alpha: 1), for: .normal)
        go.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        go.addTarget(self, action: #selector(openAddress), for: .touchUpInside)

        statusLabel.textColor = UIColor(red: 0.65, green: 0.80, blue: 0.82, alpha: 1)
        statusLabel.font = UIFont.systemFont(ofSize: 12)
        statusLabel.text = "打开视频页，点右上角「译幕」开始"
        statusLabel.numberOfLines = 3

        let fsWeb = UIButton(type: .system)
        fsWeb.setTitle("全屏", for: .normal)
        fsWeb.setTitleColor(UIColor(red: 0.35, green: 0.89, blue: 0.76, alpha: 1), for: .normal)
        fsWeb.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        fsWeb.addTarget(self, action: #selector(enterWebFullscreen), for: .touchUpInside)

        // 预译全片：照 WatchTranslate 的 "Translate all subtitles in advance"
        // 不等播放走到那儿，按段从头到尾先译完，跳着看也有字幕。
        let pre = UIButton(type: .system)
        pre.setTitle("预译", for: .normal)
        pre.setTitleColor(UIColor(red: 0.35, green: 0.89, blue: 0.76, alpha: 1), for: .normal)
        pre.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        pre.addTarget(self, action: #selector(startPretranslate), for: .touchUpInside)

        // 译幕自己的播放器：字幕是播放器的一部分，点全屏字幕跟着走
        playerButton.setTitle("▶", for: .normal)
        playerButton.setTitleColor(UIColor(red: 0.35, green: 0.89, blue: 0.76, alpha: 1), for: .normal)
        playerButton.titleLabel?.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        playerButton.addTarget(self, action: #selector(openPlayer), for: .touchUpInside)
        playerButton.isEnabled = false

        let stack = UIStackView(arrangedSubviews: [addressField, go])
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        // 第二行放动作按钮，别把地址栏挤没了
        let tools = UIStackView(arrangedSubviews: [fsWeb, pre, playerButton])
        tools.axis = .horizontal
        tools.spacing = 14
        tools.alignment = .center
        let top = UIStackView(arrangedSubviews: [stack, tools, statusLabel])
        top.axis = .vertical
        top.spacing = 4
        top.isLayoutMarginsRelativeArrangement = true
        top.layoutMargins = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        topStack = top

        let root = UIStackView(arrangedSubviews: [top, webView])
        root.axis = .vertical
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        addressField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        addressField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        setupCaptionBox()
        startCaptionTicker()

        // 全屏时用的退出按钮（网页播放器自己的退出按钮在系统全屏里才有，
        // 我们不走系统全屏，所以自己给一个）
        fsExitButton.setTitle("退出全屏", for: .normal)
        fsExitButton.setTitleColor(.white, for: .normal)
        fsExitButton.backgroundColor = UIColor(white: 0, alpha: 0.55)
        fsExitButton.layer.cornerRadius = 14
        fsExitButton.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        fsExitButton.addTarget(self, action: #selector(exitFullscreenTapped), for: .touchUpInside)
        fsExitButton.isHidden = true
        fsExitButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(fsExitButton)
        NSLayoutConstraint.activate([
            fsExitButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            fsExitButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            fsExitButton.heightAnchor.constraint(equalToConstant: 28)
        ])

        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(image: UIImage(systemName: "folder"), style: .plain, target: self, action: #selector(openLibrary)),
            UIBarButtonItem(title: "译幕", style: .done, target: self, action: #selector(toggleTranslate)),
            UIBarButtonItem(image: UIImage(systemName: "gearshape"), style: .plain, target: self, action: #selector(openSettings))
        ]
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "后退", style: .plain, target: self, action: #selector(goBack))

        load(URL(string: "https://www.bing.com")!)
    }

    // MARK: - 原生字幕条

    /// 页面里那层字幕盖要是没画出来（某些站的播放器结构很怪），
    /// 原生这边还有一份，横在画面底下，保证看得到字。
    private func setupCaptionBox() {
        captionBox.backgroundColor = UIColor(red: 0, green: 0, blue: 0, alpha: 0.62)
        captionBox.layer.cornerRadius = 10
        captionBox.isHidden = true
        // 字幕条要跟着视频画面摆位置，所以用 frame 摆，不用约束
        captionBox.translatesAutoresizingMaskIntoConstraints = true

        captionZh.textColor = .white
        captionZh.font = UIFont.systemFont(ofSize: 19, weight: .semibold)
        captionZh.numberOfLines = 2
        captionZh.textAlignment = .center

        captionSrc.textColor = UIColor(red: 0.85, green: 0.90, blue: 0.91, alpha: 1)
        captionSrc.font = UIFont.systemFont(ofSize: 13)
        captionSrc.numberOfLines = 2
        captionSrc.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [captionZh, captionSrc])
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        captionBox.addSubview(stack)
        view.addSubview(captionBox)
        captionStack = stack

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: captionBox.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: captionBox.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: captionBox.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: captionBox.trailingAnchor, constant: -12)
        ])
        // 初始先缩在角落，等知道视频在哪儿再挪到画面下面
        captionBox.frame = CGRect(x: 12, y: 0, width: 1, height: 58)
    }

    /// 常驻的字幕刷新定时器。
    ///
    /// 2.21：以前这个循环是 run() 里的一段，条件是「正在翻译」。
    /// 预译一结束条件就不成立了，循环退出 —— 全屏之后字幕就冻在最后一句不动；
    /// 同一根因下字幕条的 frame 也停在竖屏的坐标上，横屏后直接跑到屏幕外。
    /// 现在它跟翻译状态无关，一直跑。
    private func startCaptionTicker() {
        captionTimer?.invalidate()
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.tickCaption()
            }
        }
        // .common：菜单栏转圈、滚动的时候也会继续走
        RunLoop.main.add(timer, forMode: .common)
        captionTimer = timer
    }

    private func tickCaption() async {
        let now = await currentTime()
        updateNativeCaption(now: now)
        // 2.25：页面现场状态改成常驻推送。
        // 以前这条只在「预译循环」里发，缓存一命中预译 0.2 秒就结束，
        // 于是诊断全瞎 —— 全屏字幕在不在、字幕盖挂在哪、视口多大，都看不到
        // （2.24 那次查全屏就是这么查了半天）。
        // 现在挂在常驻的字幕刷新上，每 5 秒一份，跟有没有在翻译无关。
        if Date().timeIntervalSince(lastPageDiag) > 5 {
            lastPageDiag = Date()
            if let diag = await pageDiag() {
                tapDiag = diag
                Diagnostics.send(["stage": "page-diag", "diag": diag, "sent": engine.sentCount])
            }
        }
    }

    /// 转屏：字幕条是按 frame 摆的，Auto Layout 不会替它挪位置 ——
    /// 不重新摆一次，横过来它就停在竖屏的坐标上，跑到屏幕外看不见了。
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                let now = await self.currentTime()
                self.updateNativeCaption(now: now)
            }
        }, completion: nil)
    }

    /// 按画面当前时间挑一条字幕，画到原生字幕条上
    private func updateNativeCaption(now: Double) {
        var hit: Caption? = nil
        for cue in cues where now >= cue.start && now < cue.end {
            hit = cue
            break
        }
        if hit == nil {
            // 没有正好覆盖当前时间的那条，就显示「已经开口」的最新一条。
            // 绝不能拿还没说到的那条：画面一暂停，字幕就会一直往前跳，看着跟画面对不上。
            var best: Caption? = nil
            for cue in cues where cue.start <= now && now - cue.end <= 5 {
                if best == nil || cue.start > best!.start { best = cue }
            }
            hit = best
        }
        if let cue = hit {
            captionZh.text = cue.zh
            captionSrc.text = cue.src
            captionSrc.isHidden = cue.src.isEmpty
        }
        placeCaptionBox(hasCue: hit != nil)
    }

    /// 原生字幕条贴在视频画面正下方，不是屏幕最底下。
    /// 页面里那层字幕盖已经压在画面上了，就别再画一条，免得两条叠在一起。
    private func placeCaptionBox(hasCue: Bool) {
        guard hasCue else {
            captionBox.isHidden = true
            return
        }
        guard !captionPlacing else { return }
        captionPlacing = true
        Task { @MainActor in
            defer { self.captionPlacing = false }
            let state = await pageState()
            if let visible = state["overlayVisible"] as? Bool, visible {
                captionBox.isHidden = true
                return
            }
            captionBox.isHidden = false
            let boxH: CGFloat = 58
            if isFullscreen {
                // 全屏：视频铺满整块屏幕，字幕就贴在画面底部（安全区上方）。
                // 这时候网页里那层盖是藏着的，字幕只有原生这一条。
                let bottom = view.safeAreaLayoutGuide.layoutFrame.maxY
                captionBox.frame = CGRect(x: 12,
                                          y: max(0, bottom - boxH - 12),
                                          width: max(120, view.bounds.width - 24),
                                          height: boxH)
                return
            }
            let webOrigin = webView.convert(webView.bounds, to: view)
            // 缩放比：WKWebView.page 在新 SDK 上没了，
            // 改用「视图宽度 ÷ 页面视口宽度（CSS 像素）」算，效果一样。
            let viewportW = (state["innerW"] as? NSNumber)?.doubleValue ?? 0
            let scale: CGFloat = viewportW > 0 ? webView.bounds.width / CGFloat(viewportW) : 1
            var rect = CGRect.zero
            if let arr = state["videoRect"] as? [Any], arr.count >= 4 {
                let x = (arr[0] as? NSNumber)?.doubleValue ?? 0
                let y = (arr[1] as? NSNumber)?.doubleValue ?? 0
                let w = (arr[2] as? NSNumber)?.doubleValue ?? 0
                let h = (arr[3] as? NSNumber)?.doubleValue ?? 0
                rect = CGRect(x: webOrigin.minX + CGFloat(x) * scale,
                              y: webOrigin.minY + CGFloat(y) * scale,
                              width: CGFloat(w) * scale,
                              height: CGFloat(h) * scale)
            }
            if rect.width < 60 || rect.height < 20 {
                // 拿不到视频位置就退回屏幕底部
                captionBox.frame = CGRect(x: 12,
                                          y: max(webOrigin.minY, view.bounds.height - boxH - 12),
                                          width: max(120, view.bounds.width - 24),
                                          height: boxH)
            } else {
                let top = min(max(webOrigin.minY, rect.maxY - boxH),
                              view.bounds.height - boxH - 6)
                captionBox.frame = CGRect(x: rect.minX, y: top,
                                          width: max(120, rect.width), height: boxH)
            }
        }
    }

    /// 问页面：视频在哪儿、字幕盖画出来没有
    private func pageState() async -> [String: Any] {
        let script = "window.__yimu && window.__yimu.state ? window.__yimu.state() : null"
        guard let value = try? await webView.evaluateJavaScript(script),
              let object = value as? [String: Any] else { return [:] }
        return object
    }

    // MARK: - 全屏：自己拼，字幕全程都在

    /// 网页那边点全屏时通知过来：把浏览器界面收起来，字幕条交给原生画。
    func receiveFullscreen(_ on: Bool) {
        setFullscreen(on)
        Diagnostics.send(["stage": "fullscreen", "on": on])
    }

    private func setFullscreen(_ on: Bool) {
        guard on != isFullscreen else { return }
        isFullscreen = on
        // 顶栏（地址栏 + 状态）收起来，网页就铺满整块屏幕
        topStack?.isHidden = on
        navigationController?.setNavigationBarHidden(on, animated: true)
        UIApplication.shared.isIdleTimerDisabled = on
        fsExitButton.isHidden = !on
        setNeedsStatusBarAppearanceUpdate()
        // 视频位置变了，字幕条要重新摆一次
        Task { @MainActor in
            let now = await self.currentTime()
            self.updateNativeCaption(now: now)
        }
    }

    @objc private func exitFullscreenTapped() {
        let script = "window.__yimu && window.__yimu.exitFullscreen ? window.__yimu.exitFullscreen() : null"
        Task { _ = try? await self.webView.evaluateJavaScript(script) }
        setFullscreen(false)
    }

    /// 顶栏那个「全屏」：网页自己铺满整屏，字幕盖跟着画面走。
    ///
    /// 2.21/2.23 试过「交给系统播放器接管、字幕挂 <track>」，实测不成立：
    /// WKWebView 不渲染 video 的字幕轨，系统全屏里一个字都没有。
    /// 现在网页全屏由译幕自己接管，字幕保证看得见。
    /// 想要「系统播放器 + 字幕全程跟着」就点右上角的 ▶（译幕自带播放器）：
    /// 它的字幕画在播放器的 contentOverlayView 上，进系统全屏会一起带走。
    @objc private func enterWebFullscreen() {
        let script = "window.__yimu && window.__yimu.nativeFullscreen ? window.__yimu.nativeFullscreen() : null"
        Task { _ = try? await self.webView.evaluateJavaScript(script) }
    }

    // MARK: - 译幕自己的播放器

    /// 打开译幕播放器：播本地文件，字幕画在播放器里（不是网页浮层），
    /// 所以点全屏跳系统播放器时字幕跟着走 —— 这正是 WatchTranslate 的路子。
    @objc private func openPlayer() {
        guard let entry = currentEntry else {
            statusLabel.text = "这个视频还没下下来，等下载完再进播放器"
            return
        }
        let vc = YimuPlayerViewController()
        vc.modalPresentationStyle = .fullScreen
        vc.player = AVPlayer(playerItem: AVPlayerItem(url: entry.videoURL))
        vc.player?.play()
        vc.update(cues: cues)
        vc.onTime = { [weak self] t in
            guard let self else { return }
            // 播放器在放，就以播放器的位置为准：解码进度、字幕时间都跟着它走
            self.playerTime = t
        }
        vc.onClose = { [weak self] in
            guard let self else { return }
            self.playerVC = nil
            self.playerTime = nil
            let script = "window.__yimu && window.__yimu.play ? window.__yimu.play() : null"
            Task { _ = try? await self.webView.evaluateJavaScript(script) }
        }
        playerVC = vc
        // 网页先暂停，不然两个声音一起出
        let script = "window.__yimu && window.__yimu.pause ? window.__yimu.pause() : null"
        Task { _ = try? await self.webView.evaluateJavaScript(script) }
        present(vc, animated: true)
        Diagnostics.send(["stage": "player-open", "id": entry.id])
    }

    override var prefersStatusBarHidden: Bool { isFullscreen }

    override var prefersHomeIndicatorAutoHidden: Bool { isFullscreen }

    // MARK: - 页面

    @objc private func openAddress() {
        var text = (addressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return }
        load(url)
    }

    private func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    @objc private func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    // MARK: - 预译全片（WatchTranslate: Translate all subtitles in advance）

    /// 预译全片：不看视频也先把整片字幕译完。
    ///
    /// 跟 WatchTranslate 一样：
    ///   · 按段（30 秒）从前往后处理，不用等播放走到那儿；
    ///   · 做好的段存到磁盘，中途退出再进来接着做，不重做；
    ///   · 全部译完后可以一次性导出全片 SRT。
    @objc private func startPretranslate() {
        if pretranslateMode {
            // 正在预译 → 停掉，做好的段留着
            pretranslateMode = false
            pretranslateWorker?.cancel()
            pretranslateWorker = nil
            worker?.cancel()
            worker = nil
            translating = false
            statusLabel.text = "预译已停 · 做好的 \(engine.cache.count) 段留着，下次接着做"
            Diagnostics.send(["stage": "pretranslate-stop", "segments": engine.cache.count])
            return
        }
        pretranslateWorker?.cancel()
        pretranslateWorker = Task { [weak self] in
            guard let self else { return }
            await self.runPretranslate()
        }
    }

    private func runPretranslate() async {
        // 先得有个能用的视频源
        guard let info = await videoInfo() else {
            statusLabel.text = "没找到能翻译的视频：先打开视频页，让它加载出正片"
            return
        }
        let duration = info.duration > 0 ? info.duration : 0
        guard duration > 0 else {
            statusLabel.text = "还不知道这个视频多长，等它播一会儿再试"
            return
        }
        pretranslateTotal = Int(ceil(duration / Segment.length))
        pretranslateMode = true
        translating = true
        statusLabel.text = "准备预译全片：共 \(pretranslateTotal) 段"
        Diagnostics.send(["stage": "pretranslate-start", "total": pretranslateTotal,
                          "duration": duration])
        // 预译走「下载 + 按段译」这条路（不走页面内收音）
        await runDownload(pretranslate: true)
        translating = false
        pretranslateMode = false
    }

    // MARK: - 翻译

    @objc private func toggleTranslate() {
        if translating {
            translating = false
            workerToken += 1              // 旧任务结束时不要把状态改回去
            worker?.cancel()
            worker = nil
            // 预译和边看边译别同时跑（会抢同一份段缓存）
            pretranslateMode = false
            pretranslateWorker?.cancel()
            pretranslateWorker = nil
            stopTap()
            captionBox.isHidden = true
            statusLabel.text = "已停止，字幕保留"
            return
        }
        // 边看边译之前，先把预译停掉
        pretranslateMode = false
        pretranslateWorker?.cancel()
        pretranslateWorker = nil
        translating = true
        workerToken += 1
        let token = workerToken
        statusLabel.text = "正在找视频…"
        worker?.cancel()
        worker = Task { [weak self] in
            guard let self = self else { return }
            await self.run()
            if self.workerToken == token { self.translating = false }
        }
    }

    private func run() async {
        cues = []
        tapCues = []
        engine.reset()
        tapSent = 0
        tapGotSound = false
        downloadBytes = 0
        downloadDecodeUntil = -1

        // 2.21：字幕刷新搬到常驻定时器（startCaptionTicker），
        // 不再跟着 translating 生死 —— 预译停了、翻译停了，字幕照样跟画面走。

        // 主路：页面内收音
        // 预译全片不走这条：预译要的是整片按段译，不是跟着播的音。
        let mode = pretranslateMode ? "skip" : await startTap()
        if mode == "skip" {
            tapMode = false
        } else if mode == "running" {
            tapMode = true
            statusLabel.text = "页面内收音已开，等第一段声音…"
            // 2.13：只等 5 秒。跨域的站页面内收音基本取不到声音，
            // 干等 12 秒再回落，用户白等（诊断里两次都是 tap-timeout）。
            let ok = await waitForFirstSound(seconds: 5)
            if ok {
                await tapWatch()
                return
            }
            stopTap()
            statusLabel.text = "页面内收音没取到声音，改用原生下载…"
            Diagnostics.send(["stage": "tap-timeout", "diag": tapDiag, "cors": tapCors])
        } else {
            tapMode = false
        }
        // 兜底：原生下载 + 自己解码
        await runDownload()
    }

    // MARK: - 主路：页面内收音

    private func startTap() async -> String {
        tapPendingState = nil
        tapWhy = ""
        let script = "(function(){try{return (window.__yimu&&window.__yimu.tapStart())||'missing';}catch(e){return 'error';}})()"
        let now = (try? await webView.evaluateJavaScript(script)) as? String ?? "missing"
        NSLog("[Yimu] tapStart -> %@", now)
        if now == "running" { return "running" }
        if now == "no-video" { return "no-video" }
        if now == "not-supported" { return "not-supported" }
        var state = await awaitTapState(seconds: 6)
        if state == "running" { return "running" }
        if state == "failed" {
            if tapWhy == "no-cors" {
                // 这个站不给 CORS，页面内收音根本没戏。
                // 别在这儿干等用户手势了，直接走「下载文件」那条路。
                NSLog("[Yimu] tap no-cors，直接转下载")
                return "failed"
            }
            // 多半是浏览器要一个用户手势才让收音启动：让用户在页面上碰一下
            statusLabel.text = "浏览器还没放行收音：在页面上点一下视频让它播起来，我接着收"
            state = await awaitTapState(seconds: 10)
            if state == "running" { return "running" }
        }
        return "failed"
    }

    private func stopTap() {
        tapMode = false
        tapQueue.removeAll()
        let script = "window.__yimu && window.__yimu.tapStop()"
        Task { _ = try? await self.webView.evaluateJavaScript(script) }
    }

    /// 等页面回一个收音状态（running / failed）
    private func awaitTapState(seconds: Double) async -> String {
        if let pending = tapPendingState {
            tapPendingState = nil
            return pending
        }
        return await withCheckedContinuation { continuation in
            tapWait = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                await MainActor.run {
                    guard let self, let waiter = self.tapWait else { return }
                    self.tapWait = nil
                    waiter.resume(returning: "timeout")
                }
            }
        }
    }

    func receiveTapState(_ state: String, why: String, text: String, cors: [String: Any]?, mode: String) {
        NSLog("[Yimu] tap state=%@ why=%@ text=%@ mode=%@", state, why, text, mode)
        if let cors { tapCors = cors }
        if !mode.isEmpty { tapRoute = mode }
        if !why.isEmpty { tapWhy = why }
        if state == "running" {
            Diagnostics.send(["stage": "tap-running", "mode": tapRoute, "cors": tapCors, "text": text])
        }
        if let waiter = tapWait {
            tapWait = nil
            waiter.resume(returning: state)
        } else {
            tapPendingState = state
        }
    }

    func receiveProbe(cors: [String: Any]?, mode: String, mediaURL: String) {
        if let cors { tapCors = cors }
        tapRoute = mode
        Diagnostics.send(["stage": "probe", "cors": tapCors, "mode": mode, "mediaURL": mediaURL])
    }

    /// 页面里拖了进度条：旧的音频和画面对不上，丢掉重来
    func receiveReset() {
        tapQueue.removeAll()
        downloadDecodeUntil = -1
        // 拖了进度条：已经译好的段留着不重做（WatchTranslate 就是这个规矩：
        // 做好的段继续复用，只补新位置的段）。只有实时收音那条路要清掉。
        tapCues = []
        rebuildCues()
        Task { await self.pushCues() }
    }

    /// 页面交来一小段音频（16 kHz 单声道 Int16）
    func receivePCM(_ pcm: Data, at time: Double) {
        tapLastSound = Date()
        tapGotSound = true
        tapQueue.append((pcm, time))
        while tapQueue.count > 3 { tapQueue.removeFirst() }
        pumpTap()
    }

    private func pumpTap() {
        guard !tapBusy, let job = tapQueue.first else { return }
        tapQueue.removeFirst()
        tapBusy = true
        Task { [weak self] in
            guard let self = self else { return }
            var zh = "", src = ""
            var lines: [SpeechLine] = []
            do {
                let result = try await DesktopClient.shared.speech(pcm: job.pcm, lang: self.language)
                zh = result.zh
                src = result.source
                lines = result.lines
            } catch {
                if !self.isCancellation(error) {
                    NSLog("[Yimu] tap speech failed: %@", String(describing: error))
                }
            }
            self.tapBusy = false
            if !zh.isEmpty {
                let span = Double(job.pcm.count / 2) / 16000.0
                let base = max(0, job.time - span)
                // 2.21：有逐句时间戳就按句画，时间轴才准
                if !lines.isEmpty {
                    for line in lines {
                        self.tapCues.append(Caption(start: base + line.start,
                                                    end: base + line.end,
                                                    zh: line.zh, src: line.src))
                    }
                } else {
                    self.tapCues.append(Caption(start: base, end: job.time, zh: zh, src: src))
                }
                self.rebuildCues()
                self.tapSent += 1
                await self.pushCues()
                self.statusLabel.text = "页面内收音中 · 已翻译 \(self.tapSent) 段"
            }
            self.pumpTap()
        }
    }

    /// 12 秒内有没有真的收到声音
    private func waitForFirstSound(seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if tapGotSound { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return tapGotSound
    }

    /// 收音开着的时候，盯一下有没有声音、有没有换视频
    private func tapWatch() async {
        var lastDiag = Date()
        while !Task.isCancelled && translating {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            if tapSent == 0 && Date().timeIntervalSince(tapLastSound) > 8 {
                statusLabel.text = "还没收到声音：确认视频正在播、声音没静音（手机侧边的静音开关也要关掉）"
            } else if tapSent > 0 {
                statusLabel.text = "页面内收音中 · 已翻译 \(tapSent) 段"
            }
            // 每 5 秒把页面里的现场状态推回笔记本，出问题我自己就能看到
            if Date().timeIntervalSince(lastDiag) > 5 {
                lastDiag = Date()
                if let diag = await pageDiag() {
                    tapDiag = diag
                    Diagnostics.send(["stage": "tap-diag", "diag": diag, "sent": tapSent])
                }
            }
        }
    }

    private func pageDiag() async -> [String: Any]? {
        let script = "window.__yimu && window.__yimu.tapDiag ? window.__yimu.tapDiag() : null"
        guard let value = try? await webView.evaluateJavaScript(script),
              let object = value as? [String: Any] else { return nil }
        return object
    }

    // MARK: - 兜底：原生下载 + 自己解码

    private func runDownload(pretranslate: Bool = false) async {
        guard let info = await videoInfo() else {
            statusLabel.text = "没找到能翻译的视频：先在页面上把正片播起来，再点「译幕」"
            translating = false
            return
        }
        if let scheme = info.url.scheme, scheme != "https" && scheme != "http" {
            statusLabel.text = "这个站的视频是 \(info.kind)（blob 内嵌流），原生侧拿不到它的地址\n换个 MP4 / HLS 直链的站试试"
            translating = false
            return
        }
        let cookies = await pageCookies()
        let identity = await pageIdentity()
        let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        // HLS（m3u8）没法整份落成文件，直接从远端取音。
        // 非加密的 HLS 系统自己就能解（WatchTranslate 也是这么做的）。
        let isHLS = info.kind == "HLS" || info.url.path.lowercased().hasSuffix(".m3u8")
        statusLabel.text = isHLS
            ? "HLS 流：从远端直接取音（不落盘）"
            : "正在下载视频文件…（关掉声音照样能译：我们读的是文件，不靠喇叭）"
        Diagnostics.send(["stage": "download-start",
                          "mediaURL": info.url.absoluteString,
                          "pageURL": identity.referer,
                          "ua": identity.userAgent,
                          "cookies": cookieHeader,
                          "kind": info.kind,
                          "hls": isHLS])

        // 同一个视频（直链 path 相同，token 每次都不一样）已经下过就复用，
        // 别在手机里攒两份 45 MB。
        let path = info.url.path
        let title = await pageTitle()
        var entry = VideoLibrary.shared.entry(matchingPath: path)
        var target: URL
        var downloaded: Int64 = 0
        var total: Int64 = 0

        // Cookie 拼一次就够，并发的时候每路都用同一份。
        // 只带媒体域名自己的 cookie（跟 MediaDownloader.fetch 一个口径）。
        let mediaHost = info.url.host ?? ""
        let mediaCookies = cookies.filter {
            $0.domain.contains(mediaHost)
                || mediaHost.contains($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
        }
        let mediaCookieHeader: String? = mediaCookies.isEmpty
            ? nil
            : mediaCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        // 2.25：复用之前先验一下这个文件是不是完整的。
        //
        // 2.25 之前，下载被打断（比如又点了一次「预译」把预译停下）时，
        // 半截文件照样被登记进片库；下一次就会「复用」它，
        // 解音轨时除了第一段以外全是「无效的采样光标」，
        // 表现就是「只有前面翻译了，后面全是空的」。
        // 真机实测（2026-12-31 20:54）：61 MB 的片子只下了 4 MB
        // 就被当成下完了，17 段里只有第 1 段解出了声音。
        if let e = entry, !isHLS {
            let expected = await MediaDownloader.contentLength(url: info.url,
                                                                cookieHeader: mediaCookieHeader,
                                                                referer: identity.referer,
                                                                userAgent: identity.userAgent)
            if let expected, expected > e.byteSize {
                Diagnostics.send(["stage": "local-incomplete", "bytes": e.byteSize, "expected": expected])
                VideoLibrary.shared.remove(e)
                entry = nil
                statusLabel.text = "本地这份是上次没下完的（\(Int(e.byteSize / 1024 / 1024))/\(Int(expected / 1024 / 1024)) MB），已删掉，这次重新下一遍"
            }
        }

        if var existing = entry {
            target = existing.videoURL
            downloaded = existing.byteSize
            total = existing.byteSize
            if !pretranslate {
                // 边看边译：重来一遍（预译时不清，做好的段要留着）
                existing.cues = []
                existing.subtitleEnd = 0
            }
            VideoLibrary.shared.update(existing)
            entry = existing
            currentEntry = existing
            playerButton.isEnabled = true
            statusLabel.text = "本地已有这个视频，直接开始翻译…"
            Diagnostics.send(["stage": "reuse-local", "id": existing.id, "bytes": downloaded])
        } else if isHLS {
            // HLS 不落盘：直接拿远端地址去取音
            target = info.url
        } else {
            // 2.11：文件不再落在临时目录，改落片库 —— 用户要自己决定保存还是删除
            LibraryPaths.ensure()
            let name = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).mp4"
            let file = LibraryPaths.video.appendingPathComponent(name)
            FileManager.default.createFile(atPath: file.path, contents: nil)
            target = file
        }
        let chunk: Int64 = 4 * 1024 * 1024
        let parallel = 6
        // 远端取音（HLS）要带的请求头：防盗链的站认 UA / Referer / Cookie
        var remoteHeaders: [String: String] = [:]
        if !identity.userAgent.isEmpty { remoteHeaders["User-Agent"] = identity.userAgent }
        if !identity.referer.isEmpty { remoteHeaders["Referer"] = identity.referer }
        if let h = mediaCookieHeader, !h.isEmpty { remoteHeaders["Cookie"] = h }

        // 2.17：先探一下能不能「只取音」。
        // 能的话就不用等整份视频下完才开始译字幕 —— 每一段只拉它自己那几个字节。
        // 探不到（服务器不理 Range / moov 拿不到）就照旧走整份下载那条路。
        if entry == nil && !isHLS {
            if let src = try? await MediaDownloader.probeAudioSource(url: info.url,
                                                                     cookieHeader: mediaCookieHeader,
                                                                     referer: identity.referer,
                                                                     userAgent: identity.userAgent) {
                Diagnostics.send(["stage": "probe-audio-only", "ok": true,
                                  "samples": src.track.samples.count,
                                  "audioBytes": src.track.totalAudioBytes,
                                  "trackDuration": src.track.duration])
                if await runAudioOnly(pretranslate: pretranslate, info: info, source: src,
                                      cookieHeader: mediaCookieHeader,
                                      referer: identity.referer, userAgent: identity.userAgent,
                                      title: title, path: path) {
                    return
                }
                // 只取音这条路走不通（解不出声音）：照旧整份下载
                Diagnostics.send(["stage": "audio-only-fallback", "ok": false])
            }
            Diagnostics.send(["stage": "probe-audio-only", "ok": false])
        }

        do {
            if entry == nil && !isHLS {
                // 整份只下一次。2.9 在这里出过一个 bug：下完又接着下，
                // 文件被追加成两倍还停不下来。
                let handle = try FileHandle(forWritingTo: target)
                // 2.13：并发拉。单条流只有 1 MB/s，47 MB 要 45 秒 —— 用户干等着，
                // 字幕根本追不上画面。6 路一起拉，8 秒就下完。
                var mode = "parallel"
                do {
                    let head = try await MediaDownloader.fetchRaw(url: info.url, cookieHeader: mediaCookieHeader,
                                                                referer: identity.referer,
                                                                userAgent: identity.userAgent,
                                                                range: 0...(chunk - 1))
                    if head.status == 206 {
                        total = head.totalLength ?? 0
                        try handle.write(contentsOf: head.data)
                        downloaded = Int64(head.data.count)
                        downloadBytes = downloaded
                        if total > downloaded { mode = "parallel" }
                        else if total == downloaded { mode = "whole" }
                        else { mode = "sequential" }
                    } else if head.status == 200 {
                        // 服务器不理 Range，整份一次就下来了
                        try handle.write(contentsOf: head.data)
                        downloaded = Int64(head.data.count)
                        downloadBytes = downloaded
                        total = downloaded
                        mode = "whole"
                    } else {
                        mode = "sequential"
                    }
                    Diagnostics.send(["stage": "download-chunk", "status": head.status,
                                      "bytes": head.data.count, "total": total,
                                      "downloaded": downloaded, "mode": mode])
                } catch {
                    mode = "sequential"
                    Diagnostics.send(["stage": "download-probe-error", "error": describe(error)])
                }

                if mode == "parallel" {
                    var ranges: [ClosedRange<Int64>] = []
                    var off = downloaded
                    while off < total {
                        let end = min(off + chunk - 1, total - 1)
                        ranges.append(off...end)
                        off += chunk
                    }
                    var i = 0
                    while i < ranges.count {
                        if Task.isCancelled { break }
                        let upper = min(i + parallel, ranges.count)
                        let batch = Array(ranges[i..<upper])
                        var got = 0
                        do {
                            let parts = try await MediaDownloader.fetchBatch(url: info.url, cookieHeader: mediaCookieHeader,
                                                                              referer: identity.referer,
                                                                              userAgent: identity.userAgent,
                                                                              ranges: batch)
                            for (_, data) in parts {
                                try handle.write(contentsOf: data)
                                downloaded += Int64(data.count)
                                got += data.count
                            }
                        } catch {
                            // 这一批不行就退回单流慢慢拉
                            Diagnostics.send(["stage": "download-batch-error", "error": describe(error)])
                            for r in batch {
                                if Task.isCancelled { break }
                                let res = try await MediaDownloader.fetchRaw(url: info.url, cookieHeader: mediaCookieHeader,
                                                                            referer: identity.referer,
                                                                            userAgent: identity.userAgent,
                                                                            range: r)
                                try handle.write(contentsOf: res.data)
                                downloaded += Int64(res.data.count)
                                got += res.data.count
                            }
                        }
                        downloadBytes = downloaded
                        statusLabel.text = "正在下载 \(Int(downloaded / 1024 / 1024)) MB / \(Int(total / 1024 / 1024)) MB（\(parallel) 路并发）"
                        Diagnostics.send(["stage": "download-chunk", "status": 206,
                                          "bytes": got, "total": total, "downloaded": downloaded])
                        i = upper
                    }
                } else if mode == "sequential" {
                    statusLabel.text = "这个服务器不支持分段下载，改成一段段下…"
                    while !Task.isCancelled {
                        let result = try await MediaDownloader.fetchRaw(url: info.url, cookieHeader: mediaCookieHeader,
                                                                      referer: identity.referer,
                                                                      userAgent: identity.userAgent,
                                                                      range: downloaded...(downloaded + chunk - 1))
                        if result.data.isEmpty { break }
                        try handle.write(contentsOf: result.data)
                        downloaded += Int64(result.data.count)
                        downloadBytes = downloaded
                        if let t = result.totalLength, t > 0 { total = t }
                        statusLabel.text = "正在下载 \(Int(downloaded / 1024 / 1024)) MB / \(Int(total / 1024 / 1024)) MB"
                        Diagnostics.send(["stage": "download-chunk", "status": result.status,
                                          "bytes": result.data.count, "total": total,
                                          "downloaded": downloaded])
                        if total > 0 && downloaded >= total { break }
                        if result.data.count < Int(chunk) { break }
                    }
                }
                try handle.close()
                // 2.25：没下完就不算数。
                // 以前下载被打断时，半截文件照样被登记进片库，
                // 下次「复用」它 → 除了第一段以外全都解不出声音
                // （AVFoundationErrorDomain -11880 无效的采样光标），
                // 表现就是「只有前面翻译了」。
                // 现在：残缺文件删掉、不登记，下次从头下一遍。
                if total > 0 && downloaded < total {
                    Diagnostics.send(["stage": "download-incomplete", "bytes": downloaded, "total": total])
                    try? FileManager.default.removeItem(at: target)
                    statusLabel.text = "下载没下完（\(Int(downloaded / 1024 / 1024))/\(Int(total / 1024 / 1024)) MB），已作废；再点一次「预译」会从头下"
                    return
                }
                Diagnostics.send(["stage": "download-done", "bytes": downloaded, "total": total])

                // 下完了登记进片库
                let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? downloaded
                entry = VideoLibrary.shared.register(title: title,
                                                     sourceURL: info.url.absoluteString,
                                                     sourcePath: path,
                                                     fileName: target.lastPathComponent,
                                                     byteSize: size,
                                                     duration: info.duration)
                currentEntry = entry
                playerButton.isEnabled = true
                statusLabel.text = "已下载 \(Int(size / 1024 / 1024)) MB · 点右上角文件夹可导出带字幕的成品"
            }

            await runSegmentLoop(source: isHLS ? .remote(target, headers: remoteHeaders) : .local(target),
                                 cacheKey: entry?.id ?? path,
                                 duration: info.duration,
                                 pretranslate: pretranslate)
            syncLibrary(entry)
        } catch {
            if Task.isCancelled || isCancellation(error) { return }
            let detail = describe(error)
            statusLabel.text = "取音轨失败：\(detail)\n源=\(info.kind) \(info.url.absoluteString)"
            Diagnostics.send(["stage": "download-error", "error": detail,
                              "mediaURL": info.url.absoluteString, "downloaded": downloaded])
            syncLibrary(entry)
        }
        // 2.11：视频文件留在片库里，删不删由用户自己决定
    }

    /// 段循环：按段取音频 -> 识别 -> 翻译 -> 按段缓存
    ///
    /// source 决定每一段的音频从哪儿来：
    ///   · .local    本地已经下好的整个视频（老路）
    ///   · .remote   HLS 之类没法整份下下来的，直接从远端地址取
    ///   · .ranged   2.17：只拉这一段音频自己那几个字节，回来重封装再解
    private func runSegmentLoop(source: SegmentAudioSource,
                                cacheKey: String,
                                duration: Double,
                                pretranslate: Bool) async {
        // 2.16：段缓存挂到这个视频上。
        // 上次译好的段直接复用（WatchTranslate：做好的段不重做、不重复收费），
        // 这次只补没做过的段。
        engine.attach(key: cacheKey, duration: duration)
        engine.language = language
        if pretranslate {
            // 预译按视频自己的时长算段数
            let d = duration > 0 ? duration : 0
            if d > 0 {
                engine.setDuration(d)
                pretranslateTotal = Int(ceil(d / Segment.length))
            }
        }
        rebuildCues()
        await pushCues()
        // 恢复出来的字幕写回片库（片库里就能看到进度）
        syncLibrary(currentEntry)

        // 边看边解：按视频当前播放位置往后解。
        // 字幕时间就是文件里的时间，也就是画面时间 —— 严格对齐，不追不赶。
        var desktopChecked = false
        let lang = language
        // 同时最多处理几段。台式机是本地模型，再多也是排队，
        // 2 段 x 段内 3 块并发 = 6 个请求在飞。
        let maxConcurrentSegments = 2
        while !Task.isCancelled {
            let now = await currentTime()
            if !desktopChecked {
                desktopChecked = true
                var ok = false
                var err = ""
                do {
                    ok = try await DesktopClient.shared.check()
                } catch {
                    err = describe(error)
                }
                Diagnostics.send(["stage": "desktop-check", "ok": ok, "error": err])
            }

            // 当前段 + 后面 3 段：都备好了，字幕才不会断。
            // 已经做过的段在缓存里，不会重做；拖进度条也只补新位置的段。
            let current = Segment.index(of: now)
            var want: [Int] = []
            if pretranslateMode {
                // 预译：从最早的没做的段开始，一路往后。
                // （WatchTranslate：预译就是按顺序把整片跑完，不用等播放走到那儿。）
                var i = 0
                while i < max(pretranslateTotal, 1) {
                    if engine.cache[i] == nil && !engine.running.contains(i) {
                        want.append(i)
                    }
                    i += 1
                }
                // 整片都做完了就收工
                if want.isEmpty && pretranslateTotal > 0 && engine.cache.count >= pretranslateTotal {
                    pretranslateMode = false
                    statusLabel.text = "全片预译完成：\(pretranslateTotal) 段 · \(engine.cueCount) 句字幕"
                    Diagnostics.send(["stage": "pretranslate-done", "segments": engine.cache.count,
                                      "cues": engine.cueCount, "total": pretranslateTotal])
                    break
                }
            } else {
                for i in current...(current + 3) {
                    if engine.cache[i] == nil && !engine.running.contains(i) {
                        want.append(i)
                    }
                }
            }
            let slots = max(0, maxConcurrentSegments - engine.running.count)
            for idx in want.prefix(slots) {
                engine.begin(idx)
                let from = Segment.start(idx)
                Task { [weak self] in
                    guard let self else { return }
                    await self.processSegment(index: idx, from: from, source: source, lang: lang)
                    self.engine.end(idx)
                }
            }

            let ready = engine.readyUntil
            downloadDecodeUntil = max(downloadDecodeUntil, ready)
            if pretranslateMode {
                statusLabel.text = "预译中 \(engine.cache.count)/\(pretranslateTotal) 段 · \(engine.cueCount) 句"
            } else {
                statusLabel.text = "画面 \(Int(now)) 秒 · 备到 \(Int(ready)) 秒 · 送了 \(engine.sentCount) 段 · 出 \(engine.cueCount) 句"
            }
            Diagnostics.send(["stage": "decode-progress", "now": now,
                              "decodedUntil": ready, "cues": cues.count,
                              "sent": engine.sentCount, "segments": engine.cache.count,
                              "pretranslate": pretranslateMode])
            // 有活干的时候少歇一会儿，别白白浪费时间
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        syncLibrary(currentEntry)
    }

    // MARK: - 2.17：只取音（不下整个视频）

    /// 2.17 的主路：字幕不等整份视频。
    ///
    /// 以前要等 47 MB 全下完才开始译字幕，现在每一段只拉它自己的那几个字节：
    ///   · 采样表算出「这一段音频在原文件的哪个区间」；
    ///   · Range 只要那几个字节，回来重封装成一个小 mp4；
    ///   · AVAssetReader 解出来 -> 识别 -> 翻译 -> 按段缓存。
    ///
    /// 整份视频照旧在后台下（片库和「导出带字幕成品」要它），但它不挡字幕。
    private func runAudioOnly(pretranslate: Bool,
                              info: (url: URL, time: Double, duration: Double, kind: String, playing: Bool),
                              source: Mp4AudioSource,
                              cookieHeader: String?,
                              referer: String,
                              userAgent: String,
                              title: String,
                              path: String) async -> Bool {
        // 先自检一小段（3 秒）：只取字节这条路要是解不出声音，现在就退回整份下载，
        // 别等译到一半才发现白忙。
        do {
            let probe = try await MediaDownloader.fetchAudioOnly(url: info.url,
                                                                 cookieHeader: cookieHeader,
                                                                 referer: referer, userAgent: userAgent,
                                                                 source: source, from: 0, seconds: 3)
            let tmp = try MediaDownloader.writeTemp(probe, name: "yimu-probe")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let rep = try await MediaDownloader.decodeReport(file: tmp, from: 0, seconds: 0, cueBase: 0)
            Diagnostics.send(["stage": "audio-only-selftest", "ok": rep.pcmBytes >= 1000,
                              "pcm": rep.pcmBytes, "peak": rep.peak])
            if rep.pcmBytes < 1000 { return false }
        } catch {
            Diagnostics.send(["stage": "audio-only-selftest", "ok": false, "error": describe(error)])
            return false
        }
        LibraryPaths.ensure()
        // 片库里已经有这条视频的记录就复用（上一轮可能没下完）；
        // 没有就按 path 生成一个**固定 id** 新建 —— id 固定，段缓存才能跨轮次接得上
        let name = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).mp4"
        let file = LibraryPaths.video.appendingPathComponent(name)
        var entry: LibraryEntry
        if var old = VideoLibrary.shared.entries.first(where: { $0.sourcePath == path }) {
            // 上一轮那个文件要么没了、要么没下完（byteSize 还是 0），都换个新的重下
            try? FileManager.default.removeItem(at: old.videoURL)
            old.fileName = name
            old.byteSize = 0
            VideoLibrary.shared.update(old)
            entry = old
        } else {
            entry = VideoLibrary.shared.register(title: title,
                                                 sourceURL: info.url.absoluteString,
                                                 sourcePath: path,
                                                 fileName: name,
                                                 byteSize: 0,
                                                 duration: info.duration,
                                                 id: LibraryStableId.forPath(path))
        }
        FileManager.default.createFile(atPath: file.path, contents: nil)
        currentEntry = entry
        playerButton.isEnabled = true

        // 整份视频丢后台下：片库要它，但字幕不等它
        let download = Task { [weak self] in
            await self?.downloadWholeFile(url: info.url, target: file,
                                          cookieHeader: cookieHeader, referer: referer,
                                          userAgent: userAgent, entryId: entry.id)
        }
        statusLabel.text = "只取音轨：正在拉这一段需要的音频（不用下整个视频）"
        Diagnostics.send(["stage": "audio-only-start", "id": entry.id,
                          "duration": info.duration, "audioBytes": source.track.totalAudioBytes])

        await runSegmentLoop(source: .ranged(url: info.url, cookieHeader: cookieHeader,
                                             referer: referer, userAgent: userAgent,
                                             source: source),
                             cacheKey: entry.id,
                             duration: info.duration,
                             pretranslate: pretranslate)
        _ = await download.value
        return true
    }

    /// 把整份视频下到片库（后台跑）。字幕不用等它。
    private func downloadWholeFile(url: URL, target: URL,
                                   cookieHeader: String?,
                                   referer: String, userAgent: String,
                                   entryId: String) async {
        let chunk: Int64 = 4 * 1024 * 1024
        var downloaded: Int64 = 0
        var total: Int64 = 0
        do {
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            var mode = "parallel"
            do {
                let head = try await MediaDownloader.fetchRaw(url: url, cookieHeader: cookieHeader,
                                                            referer: referer, userAgent: userAgent,
                                                            range: 0...(chunk - 1))
                if head.status == 206 {
                    total = head.totalLength ?? 0
                    try handle.write(contentsOf: head.data)
                    downloaded = Int64(head.data.count)
                    downloadBytes = downloaded
                    if total > downloaded { mode = "parallel" }
                    else if total == downloaded { mode = "whole" }
                    else { mode = "sequential" }
                } else if head.status == 200 {
                    try handle.write(contentsOf: head.data)
                    downloaded = Int64(head.data.count)
                    downloadBytes = downloaded
                    total = downloaded
                    mode = "whole"
                }
            } catch {
                mode = "sequential"
                Diagnostics.send(["stage": "bg-download-probe-error", "error": describe(error)])
            }

            if mode == "parallel" {
                var ranges: [ClosedRange<Int64>] = []
                var off = downloaded
                while off < total {
                    let end = min(off + chunk - 1, total - 1)
                    ranges.append(off...end)
                    off += chunk
                }
                // 后台只开 3 路，别把带宽占满 —— 字幕那几段还要用
                let parallel = 3
                var i = 0
                while i < ranges.count {
                    if Task.isCancelled { break }
                    let upper = min(i + parallel, ranges.count)
                    let batch = Array(ranges[i..<upper])
                    var got = 0
                    do {
                        let parts = try await MediaDownloader.fetchBatch(url: url, cookieHeader: cookieHeader,
                                                                        referer: referer, userAgent: userAgent,
                                                                        ranges: batch)
                        for (_, data) in parts {
                            try handle.write(contentsOf: data)
                            downloaded += Int64(data.count)
                            got += data.count
                        }
                    } catch {
                        for r in batch {
                            if Task.isCancelled { break }
                            let res = try await MediaDownloader.fetchRaw(url: url, cookieHeader: cookieHeader,
                                                                        referer: referer, userAgent: userAgent,
                                                                        range: r)
                            try handle.write(contentsOf: res.data)
                            downloaded += Int64(res.data.count)
                            got += res.data.count
                        }
                    }
                    downloadBytes = downloaded
                    Diagnostics.send(["stage": "bg-download", "bytes": got, "total": total,
                                      "downloaded": downloaded])
                    i = upper
                }
            } else if mode == "sequential" {
                while !Task.isCancelled {
                    let res = try await MediaDownloader.fetchRaw(url: url, cookieHeader: cookieHeader,
                                                                referer: referer, userAgent: userAgent,
                                                                range: downloaded...(downloaded + chunk - 1))
                    if res.data.isEmpty { break }
                    try handle.write(contentsOf: res.data)
                    downloaded += Int64(res.data.count)
                    downloadBytes = downloaded
                    if let t = res.totalLength, t > 0 { total = t }
                    if total > 0 && downloaded >= total { break }
                    if res.data.count < Int(chunk) { break }
                }
            }
            Diagnostics.send(["stage": "bg-download-done", "bytes": downloaded, "total": total])
        } catch {
            Diagnostics.send(["stage": "bg-download-error", "error": describe(error)])
        }
        // 下完了把真实大小写回片库
        let attrs = try? FileManager.default.attributesOfItem(atPath: target.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? downloaded
        if var e = VideoLibrary.shared.entries.first(where: { $0.id == entryId }) {
            e.byteSize = size
            VideoLibrary.shared.update(e)
            if currentEntry?.id == e.id { currentEntry = e }
        }
    }

    // MARK: - 段式处理（照 WatchTranslate 的 part）

    /// 把各段的缓存和实时收音的结果合成一份按时间排的字幕
    private func rebuildCues() {
        var all = tapCues
        all.append(contentsOf: engine.allCues)
        all.sort { $0.start < $1.start }
        // 2.27：一句一条字幕。
        // whisper 的一个时间段里经常塞 2~4 句话（真机实测：
        // 「只是为了确保你不是在装模作样。开始抚摸吧。不要试图控制自己的节奏。」）
        // 整段一起冒出来就是「一下出现很多句子在一个画面里」。
        // 这里按句末标点切开、时间按字数摊开，并顺手把重叠的时间段削平。
        cues = CaptionSplitter.split(all)
    }

    /// 处理一段：解出这一段的音频 -> 切成小块送去识别 -> 结果按段缓存
    private func processSegment(index: Int, from: Double, source: SegmentAudioSource, lang: String) async {
        _ = await engine.process(index: index, from: from, source: source)
        rebuildCues()
        await pushCues()
        // 存回片库：退出 App 再进来，字幕还在（段缓存也跟着在）
        syncLibrary(currentEntry)
    }

    // MARK: - 片库

    /// 右上角那个文件夹：看下载过的视频，导出带字幕的成品，删掉不要的
    @objc private func openLibrary() {
        let nav = UINavigationController(rootViewController: LibraryViewController())
        present(nav, animated: true)
    }

    /// 已经译出来的字幕写回片库（退出 App 再进来还在）
    private func syncLibrary(_ entry: LibraryEntry?) {
        guard var e = entry else { return }
        e.cues = cues
        e.subtitleEnd = cues.map { $0.end }.max() ?? 0
        VideoLibrary.shared.update(e)
    }

    // MARK: - 页面信息

    private func pageTitle() async -> String {
        let script = "document.title || ''"
        guard let value = try? await webView.evaluateJavaScript(script),
              let text = value as? String else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func videoInfo() async -> (url: URL, time: Double, duration: Double, kind: String, playing: Bool)? {
        let script = "(function(){var v=window.__yimu;if(!v||!v.attach())return null;var u=v.videoURL();if(!u)return null;return {url:u,time:v.currentTime(),duration:v.duration(),kind:(v.sourceKind?v.sourceKind():''),playing:(v.playing?v.playing():false)};})()"
        guard let value = try? await webView.evaluateJavaScript(script),
              let object = value as? [String: Any],
              let text = object["url"] as? String,
              let url = URL(string: text) else { return nil }
        let time = (object["time"] as? NSNumber)?.doubleValue ?? 0
        let duration = (object["duration"] as? NSNumber)?.doubleValue ?? 0
        let kind = object["kind"] as? String ?? ""
        let playing = (object["playing"] as? NSNumber)?.boolValue ?? false
        return (url, time, duration, kind, playing)
    }

    private func pageCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    private func pageIdentity() async -> (referer: String, userAgent: String) {
        let script = "(function(){var v=window.__yimu;if(!v)return null;return {ua:v.userAgent?v.userAgent():'',ref:v.pageURL?v.pageURL():''};})()"
        guard let value = try? await webView.evaluateJavaScript(script),
              let object = value as? [String: Any] else { return ("", "") }
        return (object["ref"] as? String ?? "", object["ua"] as? String ?? "")
    }

    /// 取消是用户自己按了停止，不算错误。
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    /// 把错误翻成一句用户看得懂、知道下一步该干什么的话。
    private func describe(_ error: Error) -> String {
        yimuDescribe(error)
    }

    private func currentTime() async -> Double {
        // 译幕播放器在放的时候，以播放器的位置为准
        if let t = playerTime { return t }
        let script = "window.__yimu ? window.__yimu.currentTime() : 0"
        guard let value = try? await webView.evaluateJavaScript(script),
              let number = value as? NSNumber else { return 0 }
        return number.doubleValue
    }

    private func pushCues() async {
        let list = cues.map { ["s": $0.start, "e": $0.end, "zh": $0.zh, "src": $0.src] }
        guard let data = try? JSONSerialization.data(withJSONObject: list),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = try? await webView.evaluateJavaScript("window.__yimu && window.__yimu.cues(\(json));")
        // 播放器里的字幕也跟着更新（翻译是边跑边出的）
        playerVC?.update(cues: cues)
    }

    // MARK: - 设置

    @objc private func openSettings() {
        let alert = UIAlertController(title: "连接台式机", message: "台式机上运行译幕 2.2 并点「开启手机连接」。密钥在台式机页面最下面的「原有文字试译与 API 设置」里。", preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "台式机地址，例如 192.168.31.106"
            field.text = Pairing.shared.host
            field.keyboardType = .numbersAndPunctuation
        }
        alert.addTextField { field in
            field.placeholder = "访问密钥 ls-…"
            field.text = Pairing.shared.token
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "测试连接", style: .default) { [weak self] _ in
            self?.savePairing(from: alert)
            Task { [weak self] in
                guard let self else { return }
                do {
                    let ok = try await DesktopClient.shared.check()
                    self.statusLabel.text = ok ? "台式机已连接" : "台式机没有认出这个密钥"
                } catch {
                    self.statusLabel.text = error.localizedDescription
                }
            }
        })
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            self?.savePairing(from: alert)
        })
        alert.addAction(UIAlertAction(title: "诊断", style: .default) { [weak self] _ in
            Task { [weak self] in
                guard let self = self else { return }
                var lines: [String] = []
                do {
                    let ok = try await DesktopClient.shared.check()
                    lines.append(ok ? "台式机：连上了" : "台式机：密钥不被接受")
                } catch {
                    lines.append("台式机：" + self.describe(error))
                }
                if let info = await self.videoInfo() {
                    lines.append("视频源：\(info.kind) 播放中=\(info.playing)")
                    lines.append("直链：\(info.url.absoluteString)")
                } else {
                    lines.append("页面里没找到能翻译的视频")
                }
                if let diag = await self.pageDiag() {
                    lines.append("收音：\(diag["mode"] ?? "?") 帧数=\(diag["frames"] ?? 0) 上下文=\(diag["ctxState"] ?? "?")")
                }
                let text = lines.joined(separator: "  |  ")
                self.statusLabel.text = text
                NSLog("[Yimu] diag: %@", text)
                Diagnostics.send(["stage": "manual-diag", "diag": self.tapDiag, "text": text])
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func savePairing(from alert: UIAlertController) {
        Pairing.shared.host = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        Pairing.shared.token = (alert.textFields?.last?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        Pairing.shared.save()
        statusLabel.text = "已保存台式机信息"
    }
}

extension BrowserViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        openAddress()
        return true
    }
}
