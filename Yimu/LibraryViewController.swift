// 片库：手机本地下载过的视频 + 已译出来的字幕。
// 保存、删除、导出带字幕的成品，都在这一页里做。
import UIKit
import AVFoundation
import AVKit

@MainActor
final class LibraryViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {

    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var entries: [LibraryEntry] = []
    private let busy = BusyView()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "片库"
        view.backgroundColor = UIColor(red: 0.05, green: 0.10, blue: 0.12, alpha: 1)
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "全部清空", style: .plain,
                                                            target: self, action: #selector(clearAll))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "关闭", style: .done,
                                                             target: self, action: #selector(close))
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor(red: 0.2, green: 0.3, blue: 0.33, alpha: 1)
        table.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    private func reload() {
        VideoLibrary.shared.load()
        entries = VideoLibrary.shared.entries
        table.reloadData()
    }

    // MARK: - 列表

    func numberOfSections(in tableView: UITableView) -> Int { 1 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        entries.count
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if entries.isEmpty {
            return "还没有下载过的视频\n译完一次「译幕」，下载的文件就会出现在这里"
        }
        let total = Double(VideoLibrary.shared.totalBytes()) / 1048576.0
        return String(format: "共 %d 个视频 · 占用 %.1f MB\n删掉就是真的删了，手机空间自己拿回来", entries.count, total)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell") ?? UITableViewCell()
        let entry = entries[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = entry.title
        content.secondaryText = describe(entry)
        content.textProperties.color = .white
        content.textProperties.numberOfLines = 2
        content.secondaryTextProperties.color = UIColor(red: 0.65, green: 0.80, blue: 0.82, alpha: 1)
        content.secondaryTextProperties.numberOfLines = 3
        cell.contentConfiguration = content
        cell.backgroundColor = UIColor(red: 0.09, green: 0.16, blue: 0.19, alpha: 1)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let entry = entries[indexPath.row]
        let sheet = UIAlertController(title: entry.title, message: describe(entry), preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "用译幕播放器播放", style: .default) { [weak self] _ in
            self?.play(entry)
        })
        sheet.addAction(UIAlertAction(title: "导出带字幕成品", style: .default) { [weak self] _ in
            self?.export(entry)
        })
        sheet.addAction(UIAlertAction(title: "只导出字幕文件 (.srt)", style: .default) { [weak self] _ in
            self?.exportSRT(entry)
        })
        sheet.addAction(UIAlertAction(title: "存到文件（原片）", style: .default) { [weak self] _ in
            self?.shareOriginal(entry)
        })
        sheet.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            self?.confirmDelete(entry)
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = tableView
            pop.sourceRect = tableView.rectForRow(at: indexPath)
        }
        present(sheet, animated: true)
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath)
        -> UISwipeActionsConfiguration? {
        let entry = entries[indexPath.row]
        let del = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, done in
            self?.confirmDelete(entry)
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [del])
    }

    private func describe(_ entry: LibraryEntry) -> String {
        let mb = Double(entry.byteSize) / 1048576.0
        let dur = entry.duration > 0 ? "\(Int(entry.duration) / 60)分\(Int(entry.duration) % 60)秒" : "时长未知"
        let end = entry.subtitleEnd
        let progress = end > 0 ? "已译到 \(Int(end) / 60)分\(Int(end) % 60)秒" : "还没字幕"
        // 2.16：段缓存落在磁盘上，这里读出来看预译到第几段了
        let book = SegmentBook.load(for: entry.id)
        let done = book.segments.count
        let total = book.duration > 0 ? Int(ceil(book.duration / Segment.length)) : 0
        var extra = ""
        if total > 0 && done > 0 {
            extra = done >= total ? " · 整片已译完" : " · 预译 \(done)/\(total) 段"
        }
        return String(format: "%.1f MB · %@ · 字幕 %d 句（%@）%@", mb, dur, entry.cues.count, progress, extra)
    }

    // MARK: - 动作

    /// 用译幕播放器放这个视频：字幕画在播放器里（不是网页浮层），
    /// 所以点全屏跳系统播放器时字幕跟着走。
    private func play(_ entry: LibraryEntry) {
        guard FileManager.default.fileExists(atPath: entry.videoURL.path) else {
            alert("原片文件已经不在了，删掉这条记录吧。")
            return
        }
        let vc = YimuPlayerViewController()
        vc.modalPresentationStyle = .fullScreen
        vc.player = AVPlayer(playerItem: AVPlayerItem(url: entry.videoURL))
        vc.player?.play()
        vc.update(cues: entry.cues)
        presentAfterSheet(vc)
    }

    /// 导出带字幕的成品：烧录进画面，再丢给系统分享面板
    private func export(_ entry: LibraryEntry) {
        guard !entry.cues.isEmpty else {
            alert("这个视频还没有字幕，导不出带字幕的成品。\n先译一次，字幕出来再来。")
            return
        }
        busy.show("正在烧录字幕…（整片要几分钟，别关 App）", in: view)
        Diagnostics.send(["stage": "export-start", "bytes": entry.byteSize,
                          "cues": entry.cues.count, "duration": entry.duration])
        let started = Date()
        Task { [weak self] in
            guard let self = self else { return }
            // 进度最多每 20% 报一次，别把诊断打爆
            var lastStep = -1
            do {
                let product = try await SubtitleExporter.export(video: entry.videoURL,
                                                                 cues: entry.cues,
                                                                 name: entry.productName) { p in
                    self.busy.setProgress(p)
                    let step = Int(p * 5)
                    if step != lastStep {
                        lastStep = step
                        Diagnostics.send(["stage": "export-progress", "percent": Int(p * 100)])
                    }
                }
                self.busy.hide()
                let attrs = try? FileManager.default.attributesOfItem(atPath: product.video.path)
                let outBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                Diagnostics.send(["stage": "export-done",
                                  "seconds": Int(Date().timeIntervalSince(started)),
                                  "videoBytes": outBytes])
                self.share([product.video, product.srt])
            } catch {
                self.busy.hide()
                Diagnostics.send(["stage": "export-error", "error": error.localizedDescription])
                self.alert(error.localizedDescription)
            }
        }
    }

    /// 只导出字幕文件（不烧录）。
    /// 对应 WatchTranslate 的 "one export gives you subtitles for the whole video"：
    /// 预译全片做完后，一次导出就是整片的字幕。
    private func exportSRT(_ entry: LibraryEntry) {
        guard !entry.cues.isEmpty else {
            alert("这个视频还没有字幕，导不出来。\n先译一次，或者用「预译」把整片译完。")
            return
        }
        let name = entry.productName + ".srt"
        let url = LibraryPaths.product.appendingPathComponent(name)
        LibraryPaths.ensure()
        let text = SubtitleExporter.srtText(entry.cues)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            share([url])
        } catch {
            alert("导出失败：\(error.localizedDescription)")
        }
    }

    /// 原片丢给分享面板（用户自己选存到「文件」哪里）
    private func shareOriginal(_ entry: LibraryEntry) {
        guard FileManager.default.fileExists(atPath: entry.videoURL.path) else {
            alert("原片文件已经不在了，删掉这条记录吧。")
            return
        }
        share([entry.videoURL])
    }

    private func share(_ files: [URL]) {
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        presentAfterSheet(sheet)
    }

    /// 2.26：从操作面板（actionSheet）的回调里直接 present，系统会把它丢掉 ——
    /// 表现同样是「点了没反应」。统一等面板收起之后再弹。
    private func presentAfterSheet(_ vc: UIViewController) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self = self else { return }
            if let cur = self.presentedViewController, cur !== vc {
                cur.dismiss(animated: false) { self.present(vc, animated: true) }
            } else {
                self.present(vc, animated: true)
            }
        }
    }

    private func confirmDelete(_ entry: LibraryEntry) {
        let alert = UIAlertController(title: "删掉这条？",
                                      message: "原片、字幕记录和做出来的成品都会删掉，手机空间立刻回来。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "删掉", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            VideoLibrary.shared.remove(entry)
            self.reload()
        })
        alert.addAction(UIAlertAction(title: "算了", style: .cancel))
        present(alert, animated: true)
    }

    @objc private func clearAll() {
        guard !entries.isEmpty else { return }
        let alert = UIAlertController(title: "全部清空？",
                                      message: "\(entries.count) 个视频和它们的字幕都会删掉，删了就找不回来了。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "全删", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            VideoLibrary.shared.removeAll()
            self.reload()
        })
        alert.addAction(UIAlertAction(title: "算了", style: .cancel))
        present(alert, animated: true)
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    private func alert(_ message: String) {
        let box = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        box.addAction(UIAlertAction(title: "好", style: .default))
        presentAfterSheet(box)
    }
}

/// 导出时的进度遮挡：挡住重复点击
private final class BusyView: UIView {
    private let label = UILabel()
    private let bar = UIProgressView(progressViewStyle: .default)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.black.withAlphaComponent(0.55)
        label.textColor = .white
        label.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        label.textAlignment = .center
        label.numberOfLines = 2
        bar.progressTintColor = UIColor(red: 0.35, green: 0.89, blue: 0.76, alpha: 1)
        let stack = UIStackView(arrangedSubviews: [label, bar])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.7)
        ])
    }

    required init?(coder: NSCoder) { fatalError("不用") }

    func show(_ text: String, in parent: UIView) {
        label.text = text
        bar.progress = 0
        // 2.26：这里以前忘了关 autoresizing。
        // 开着的时候系统会按当前 frame（0×0）生成隐式约束，
        // 和下面那四条「撑满父视图」的约束打架，结果遮挡层就是 0×0，
        // 整个看不见 —— 导出其实在跑（真机日志 21:33:49 有 FigAssetExportSession
        // + H.264 压缩会话），界面上却一点反应都没有，用户只能认为「点了没反应」。
        translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(self)
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: parent.topAnchor),
            leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }

    func setProgress(_ p: Double) {
        bar.progress = Float(p)
        label.text = "正在烧录字幕… \(Int(p * 100))%"
    }

    func hide() {
        removeFromSuperview()
    }
}
