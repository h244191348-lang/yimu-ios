// 译幕 App 的浏览器：像 WatchTranslate 那样，在原网页的视频上叠加翻译字幕。
//
// 两条取音轨的路子：
//   A 页面内收音（2.8 起的主路）：页面里的 video 正在播，用 Web Audio 把正在播的
//     音频取出来交回原生。不用下载视频文件，防盗链/403/blob 全绕开。
//   B 原生拉流（兜底）：直接用 AVURLAsset 去读视频直链的音轨。
//     只在页面内收音起不来时用，普通 MP4 直链的站也能走通。
import UIKit
import WebKit

struct Caption {
    let start: Double
    let end: Double
    let zh: String
    let src: String
}

@MainActor
final class BrowserViewController: UIViewController {

    private let webView: WKWebView
    private let addressField = UITextField()
    private let statusLabel = UILabel()
    private let overlayScript: String
    private let bridge = TapBridge()

    private var worker: Task<Void, Never>?
    private var workerToken = 0
    private var cues: [Caption] = []
    private var preparedUntil: Double = 0
    private var language = "en"
    private var translating = false

    // 页面内收音的流水线
    private var tapMode = false
    private var tapQueue: [(pcm: Data, time: Double)] = []
    private var tapBusy = false
    private var tapSent = 0
    private var tapLastSound = Date()
    private var tapWait: CheckedContinuation<String, Never>?
    private var tapPendingState: String?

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

        let stack = UIStackView(arrangedSubviews: [addressField, go])
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        let top = UIStackView(arrangedSubviews: [stack, statusLabel])
        top.axis = .vertical
        top.spacing = 4
        top.isLayoutMarginsRelativeArrangement = true
        top.layoutMargins = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)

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

        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(title: "译幕", style: .done, target: self, action: #selector(toggleTranslate)),
            UIBarButtonItem(image: UIImage(systemName: "gearshape"), style: .plain, target: self, action: #selector(openSettings))
        ]
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "后退", style: .plain, target: self, action: #selector(goBack))

        load(URL(string: "https://www.bing.com")!)
    }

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

    // MARK: - 翻译

    @objc private func toggleTranslate() {
        if translating {
            translating = false
            workerToken += 1              // 旧任务结束时不要把状态改回去
            worker?.cancel()
            worker = nil
            stopTap()
            statusLabel.text = "已停止，字幕保留"
            return
        }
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
        // 主路：页面内收音
        let mode = await startTap()
        if mode == "running" {
            tapMode = true
            statusLabel.text = "页面内收音已开，等第一段声音…"
            await tapWatch()
            return
        }
        tapMode = false
        // 兜底：原生拉流
        await runNative()
    }

    // MARK: - 主路：页面内收音

    /// 让页面把正在播的声音交回来。
    /// 返回 "running" / "failed" / "no-video" / "not-supported"
    private func startTap() async -> String {
        tapPendingState = nil
        let script = "(function(){try{return (window.__yimu&&window.__yimu.tapStart())||'missing';}catch(e){return 'error';}})()"
        let now = (try? await webView.evaluateJavaScript(script)) as? String ?? "missing"
        NSLog("[Yimu] tapStart -> %@", now)
        if now == "running" { return "running" }
        if now == "no-video" { return "no-video" }
        if now == "not-supported" { return "not-supported" }
        var state = await awaitTapState(seconds: 6)
        if state == "running" { return "running" }
        if state == "failed" {
            // 多半是浏览器要一个用户手势才让收音启动：让用户在页面上碰一下
            statusLabel.text = "浏览器还没放行收音：在页面上点一下视频让它播起来，我接着收"
            state = await awaitTapState(seconds: 25)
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

    func receiveTapState(_ state: String, why: String, text: String) {
        NSLog("[Yimu] tap state=%@ why=%@ text=%@", state, why, text)
        if let waiter = tapWait {
            tapWait = nil
            waiter.resume(returning: state)
        } else {
            tapPendingState = state
        }
    }

    /// 页面里拖了进度条：旧的音频和画面对不上，丢掉重来
    func receiveReset() {
        tapQueue.removeAll()
        if !cues.isEmpty {
            cues = []
            Task { await self.pushCues() }
        }
    }

    /// 页面交来一小段音频（16 kHz 单声道 Int16）
    func receivePCM(_ pcm: Data, at time: Double) {
        tapLastSound = Date()
        tapQueue.append((pcm, time))
        // 落后太多就丢最老的，宁可少翻几句也别字幕越落越远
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
            do {
                let result = try await DesktopClient.shared.speech(pcm: job.pcm, lang: self.language)
                zh = result.zh
                src = result.source
            } catch {
                if !self.isCancellation(error) {
                    NSLog("[Yimu] tap speech failed: %@", String(describing: error))
                }
            }
            self.tapBusy = false
            if !zh.isEmpty {
                let span = Double(job.pcm.count / 2) / 16000.0
                self.cues.append(Caption(start: max(0, job.time - span), end: job.time, zh: zh, src: src))
                self.tapSent += 1
                await self.pushCues()
                self.statusLabel.text = "页面内收音中 · 已翻译 \(self.tapSent) 段"
            }
            self.pumpTap()
        }
    }

    /// 收音开着的时候，盯一下有没有声音、有没有换视频
    private func tapWatch() async {
        while !Task.isCancelled && translating {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            if tapSent == 0 && Date().timeIntervalSince(tapLastSound) > 8 {
                statusLabel.text = "还没收到声音：确认视频正在播、声音没静音（手机侧边的静音开关也要关掉）"
            } else if tapSent > 0 {
                statusLabel.text = "页面内收音中 · 已翻译 \(tapSent) 段"
            }
        }
    }

    // MARK: - 兜底：原生拉流

    private func runNative() async {
        guard var info = await videoInfo() else {
            statusLabel.text = "没找到能翻译的视频：先在页面上把正片播起来，再点「译幕」"
            translating = false
            return
        }
        preparedUntil = info.time
        // blob: / 页面内嵌流（MSE）原生侧读不到，只能换路子
        if let scheme = info.url.scheme, scheme != "https" && scheme != "http" {
            statusLabel.text = "这个站的视频是 \(info.kind)（\(scheme): 页面内嵌流），原生侧取不到音轨\n换普通 MP4 直链的站，或改走 Hearvia 那条路（听系统声音，不挑源）"
            translating = false
            return
        }
        let cookies = await pageCookies()
        let identity = await pageIdentity()
        var note = "正在预读音轨…"
        if !info.kind.isEmpty { note += "（\(info.kind)）" }
        if !info.playing { note += "，视频现在是暂停的" }
        statusLabel.text = note
        var lastCheck = Date()
        var currentURL = info.url.absoluteString
        while !Task.isCancelled {
            let now = await currentTime()
            // 换页面了：字幕重置，从新位置重新预读
            if Date().timeIntervalSince(lastCheck) > 2 {
                lastCheck = Date()
                if let url = await currentVideoURL(), url != currentURL {
                    currentURL = url
                    if let parsed = URL(string: url) { info.url = parsed }
                    cues = []
                    preparedUntil = now
                    await pushCues()
                }
            }
            if now + 30 > preparedUntil {
                let from = preparedUntil
                let end = info.duration > 0 ? min(info.duration, from + AudioExtractor.blockSeconds) : from + AudioExtractor.blockSeconds
                if end - from >= 1 {
                    preparedUntil = end
                    var stage = "取音轨"
                    do {
                        let segments = try await AudioExtractor.segments(url: info.url, from: from, seconds: end - from, cookies: cookies, referer: identity.referer, userAgent: identity.userAgent)
                        stage = "送台式机"
                        for segment in segments {
                            if Task.isCancelled { return }
                            let result = try await DesktopClient.shared.speech(pcm: segment.pcm, lang: language)
                            if result.zh.isEmpty { continue }
                            cues.append(Caption(start: segment.start, end: segment.end, zh: result.zh, src: result.source))
                            await pushCues()
                        }
                        statusLabel.text = "前方可用 \(Int(max(0, preparedUntil - now))) 秒"
                    } catch {
                        // 取消是用户自己按了停止，不该当成错误显示出来
                        if Task.isCancelled || isCancellation(error) { break }
                        let detail = describe(error)
                        if stage == "取音轨" {
                            statusLabel.text = "取音轨失败：\(detail)\n源=\(info.kind) \(info.url.absoluteString)\nHLS／加密／防盗链的站 App 读不到音轨，换普通 MP4 直链，或改走 Hearvia 那条路"
                        } else {
                            statusLabel.text = "\(stage)失败：\(detail)"
                        }
                        NSLog("[Yimu] stage=%@ error=%@ domain=%@ code=%d url=%@ kind=%@",
                              stage, String(describing: error),
                              (error as NSError).domain, (error as NSError).code,
                              info.url.absoluteString, info.kind)
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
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

    /// 页面里已有的 Cookie：有些站的音轨要带登录态才给。
    private func pageCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    /// 页面自己的 UA 和地址：取音轨时原样带给媒体请求（防盗链站大多要 Referer）。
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
    /// 末尾带 domain/code，因为「操作已停止」这种系统文案说不清到底是谁取消的。
    private func describe(_ error: Error) -> String {
        let ns = error as NSError
        let tail = "（\(ns.domain) \(ns.code)）"
        if error is CancellationError { return "已停止 \(tail)" }
        if let desktop = error as? DesktopError {
            if case let .http(code, _) = desktop {
                switch code {
                case 401, 403: return "台式机不认这个密钥：点右上角齿轮重新填访问密钥"
                case 1100: return "台式机会话过期了：在电脑上重登一次 Apple 账号再回来"
                case 400: return "台式机说这段音频它不收（400），换一段视频试试"
                default: break
                }
            }
            return (desktop.errorDescription ?? "台式机出错了") + tail
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return "请求被系统取消了 \(tail)"
            case .notConnectedToInternet: return "手机没联网，或者连的不是家里那个 Wi-Fi"
            case .cannotFindHost: return "台式机地址写错了：点右上角齿轮改一下"
            case .cannotConnectToHost: return "连不上台式机：确认 2.2 开着「开启手机连接」，且两台机器同一个 Wi-Fi"
            case .timedOut: return "台式机一直没回话，识别可能超时了"
            case .networkConnectionLost: return "和台式机的连接断了"
            case .dataNotAllowed: return "系统拦了局域网请求：设置 → 隐私与安全性 → 本地网络"
            default: return "网络错误：\(urlError.localizedDescription) \(tail)"
            }
        }
        return "出错了：\(error.localizedDescription) \(tail)"
    }

    private func currentTime() async -> Double {
        let script = "window.__yimu ? window.__yimu.currentTime() : 0"
        guard let value = try? await webView.evaluateJavaScript(script),
              let number = value as? NSNumber else { return 0 }
        return number.doubleValue
    }

    private func currentVideoURL() async -> String? {
        let script = "window.__yimu ? (window.__yimu.videoURL() || '') : ''"
        guard let value = try? await webView.evaluateJavaScript(script),
              let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    private func pushCues() async {
        let list = cues.map { ["s": $0.start, "e": $0.end, "zh": $0.zh, "src": $0.src] }
        guard let data = try? JSONSerialization.data(withJSONObject: list),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = try? await webView.evaluateJavaScript("window.__yimu && window.__yimu.cues(\(json));")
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
                let tapState = await self.tapState()
                lines.append("页面内收音：\(tapState)")
                let text = lines.joined(separator: "  |  ")
                self.statusLabel.text = text
                NSLog("[Yimu] diag: %@", text)
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func tapState() async -> String {
        let script = "window.__yimu ? window.__yimu.tapState() : 'missing'"
        let value = (try? await webView.evaluateJavaScript(script)) as? String ?? "missing"
        return value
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
