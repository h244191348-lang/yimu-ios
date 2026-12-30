// 译幕 App 的浏览器：像 WatchTranslate 那样，在原网页的视频上叠加翻译字幕。
// 浏览器只负责放画面和显示字幕；音频由原生侧从视频直链读出，送到台式机识别翻译。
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

    private var worker: Task<Void, Never>?
    private var cues: [Caption] = []
    private var preparedUntil: Double = 0
    private var language = "en"
    private var translating = false

    init() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.websiteDataStore = .default()
        let script = (Bundle.main.url(forResource: "yimu-overlay", withExtension: "js"))
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        overlayScript = script
        webView = WKWebView(frame: .zero, configuration: config)
        super.init(nibName: nil, bundle: nil)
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
        statusLabel.numberOfLines = 1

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
            worker?.cancel()
            worker = nil
            statusLabel.text = "已停止，字幕保留"
            return
        }
        translating = true
        statusLabel.text = "正在找视频…"
        worker?.cancel()
        worker = Task { [weak self] in
            guard let self = self else { return }
            await self.run()
        }
    }

    private func run() async {
        guard var info = await videoInfo() else {
            statusLabel.text = "这一页没有可翻译的视频，先播放正片再点「译幕」"
            translating = false
            return
        }
        cues = []
        preparedUntil = info.time
        statusLabel.text = "正在预读音轨…"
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
                    do {
                        let segments = try await AudioExtractor.segments(url: info.url, from: from, seconds: end - from)
                        for segment in segments {
                            if Task.isCancelled { return }
                            let result = try await DesktopClient.shared.speech(pcm: segment.pcm, lang: language)
                            if result.zh.isEmpty { continue }
                            cues.append(Caption(start: segment.start, end: segment.end, zh: result.zh, src: result.source))
                            await pushCues()
                        }
                        statusLabel.text = "前方可用 \(Int(max(0, preparedUntil - now))) 秒"
                    } catch {
                        statusLabel.text = error.localizedDescription
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    private func videoInfo() async -> (url: URL, time: Double, duration: Double)? {
        let script = "(function(){var v=window.__yimu;if(!v||!v.attach())return null;var u=v.videoURL();return u?{url:u,time:v.currentTime(),duration:v.duration()}:null;})()"
        guard let value = try? await webView.evaluateJavaScript(script),
              let object = value as? [String: Any],
              let text = object["url"] as? String,
              let url = URL(string: text) else { return nil }
        let time = (object["time"] as? NSNumber)?.doubleValue ?? 0
        let duration = (object["duration"] as? NSNumber)?.doubleValue ?? 0
        return (url, time, duration)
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
