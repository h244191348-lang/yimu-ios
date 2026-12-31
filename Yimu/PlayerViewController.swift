// 译幕自己的播放器 —— 照 WatchTranslate 的路子做的。
//
// 为什么要有它：
//   之前字幕是画在网页里的浮层。点网页播放器的全屏 → 跳系统播放器 →
//   整个 App 被盖住，浮层字幕自然也没了（用户反馈「全屏没字幕」的真正原因）。
//   WatchTranslate 的做法是：字幕是「播放器的一部分」，不是网页的浮层。
//   我们照着做 —— 字幕画在 contentOverlayView 上，系统进全屏时会把这一层
//   一起带进全屏播放器，所以字幕全程跟着画面走。
//
// 顺带解决另外两件事：
//   · 声音关掉照样能译：我们放的是本地文件，音轨跟播放音量没关系。
//   · 字幕位置：播放器里视频是居中的，字幕就贴在画面正下方，不会跑偏。
import AVFoundation
import AVKit
import UIKit

final class YimuPlayerViewController: AVPlayerViewController {

    private let captionBox = UIView()
    private let captionZh = UILabel()
    private let captionSrc = UILabel()
    private var cues: [Caption] = []
    private var timeObserver: Any?

    /// 播放位置变了就回调（翻译的解码进度要跟着播放器走，别跟着网页走）
    var onTime: ((Double) -> Void)?
    /// 字幕更新（翻译是边跑边出的，字幕会陆续到）
    var onClose: (() -> Void)?

    private(set) var currentSeconds: Double = 0

    // MARK: - 对外

    /// 把已译出的字幕交给播放器
    func update(cues newCues: [Caption]) {
        cues = newCues
        refreshCaption()
    }

    /// 跳到指定时间
    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupCaption()
        setupObserver()
        setupClose()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !closed && (isBeingDismissed || presentingViewController == nil) {
            closed = true
            onClose?()
        }
    }

    deinit {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
    }

    private var closed = false

    @objc private func closeTapped() {
        dismiss(animated: true)
    }

    /// 关掉播放器的按钮
    private func setupClose() {
        let close = UIButton(type: .system)
        close.setTitle("✕", for: .normal)
        close.setTitleColor(.white, for: .normal)
        close.titleLabel?.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        close.backgroundColor = UIColor(white: 0, alpha: 0.45)
        close.layer.cornerRadius = 14
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(close)
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            close.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            close.widthAnchor.constraint(equalToConstant: 28),
            close.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    // MARK: - 字幕层

    private func setupCaption() {
        captionBox.backgroundColor = UIColor(white: 0, alpha: 0.62)
        captionBox.layer.cornerRadius = 10
        captionBox.isHidden = true
        captionBox.translatesAutoresizingMaskIntoConstraints = false

        captionZh.textColor = .white
        captionZh.font = UIFont.systemFont(ofSize: 20, weight: .semibold)
        captionZh.numberOfLines = 2
        captionZh.textAlignment = .center

        captionSrc.textColor = UIColor(white: 0.88, alpha: 1)
        captionSrc.font = UIFont.systemFont(ofSize: 13)
        captionSrc.numberOfLines = 2
        captionSrc.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [captionZh, captionSrc])
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        captionBox.addSubview(stack)

        // contentOverlayView 会被系统一起带进全屏；万一没有这个视图，
        // 就退回到加在播放器自己的视图上（全屏时可能看不到，至少不崩）。
        let host: UIView
        if let overlay = contentOverlayView {
            host = overlay
        } else {
            host = view!
        }
        host.addSubview(captionBox)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: captionBox.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: captionBox.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: captionBox.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: captionBox.trailingAnchor, constant: -14),
            captionBox.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 20),
            captionBox.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -20),
            captionBox.bottomAnchor.constraint(equalTo: host.safeAreaLayoutGuide.bottomAnchor, constant: -26)
        ])
    }

    // MARK: - 播放位置

    private func setupObserver() {
        guard let player else { return }
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            let t = time.seconds.isFinite ? time.seconds : 0
            self.currentSeconds = t
            self.onTime?(t)
            self.refreshCaption(at: t)
        }
    }

    /// 按播放位置挑一条字幕画出来
    private func refreshCaption(at time: Double? = nil) {
        let now = time ?? currentSeconds
        var hit: Caption? = nil
        for cue in cues where now >= cue.start && now < cue.end {
            hit = cue
            break
        }
        if hit == nil {
            // 没有正好覆盖当前时间的那条，就显示「已经开口」的最新一条。
            // 绝不能拿还没说到的那条：画面一暂停，字幕就会一直往前跳。
            var best: Caption? = nil
            for cue in cues where cue.start <= now && now - cue.end <= 15 {
                if best == nil || cue.start > best!.start { best = cue }
            }
            hit = best
        }
        if let cue = hit {
            captionZh.text = cue.zh
            captionSrc.text = cue.src
            captionSrc.isHidden = cue.src.isEmpty
            captionBox.isHidden = false
        } else {
            captionBox.isHidden = true
        }
    }
}
