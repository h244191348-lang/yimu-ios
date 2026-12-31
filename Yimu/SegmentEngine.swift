// 段引擎 —— 照 WatchTranslate 的 part 机制做处理与缓存。
//
// WatchTranslate 的规矩（照着做）：
//   · 视频按固定长度切成段（part），段是处理与缓存的单位；
//   · 做好的段留着，继续的时候跳过，不重做
//     （"Finished parts are kept and skipped when you continue"）；
//   · 一段没有台词 = 静音或者音乐，记成空段，不影响别的段；
//   · 边看边译时永远保持「当前段 + 后面几段」已经备好；
//   · 预译全片时按段号从前往后跑，不用等播放走到那儿。
//
// 2.16 新增：段缓存落盘。
//   以前段缓存只在内存里，退出 App 就没了，重新译要再花一遍时间。
//   现在每做完一段就写进磁盘，下次进来接着做 —— 对应 WatchTranslate 的
//   "finished parts are reused and never charged twice"。
import Foundation

/// 段缓存的落盘格式。跟着片库那条记录走，退出 App 再进来接着做。
struct SegmentBook: Codable {
    /// 缓存格式版本。
    ///
    /// 2.22 起字幕改成「按句画」（每句带自己的时间戳）；
    /// 2.19 及以前存下来的是「一整块当一条字幕」，那份时间轴是错的
    /// （整段话在块开头一起冒出来）。版本对不上就当没有缓存，
    /// 让它重新识别一遍 —— 总比拿错的时间轴糊弄用户强。
    var version: Int = SegmentBook.currentVersion
    /// 段号 -> 这一段的字幕。键是字符串（JSON 对象的键只能是字符串）。
    var segments: [String: [Caption]] = [:]
    /// 全片多长（秒），用来算一共有几段
    var duration: Double = 0

    /// 当前缓存格式版本
    static let currentVersion = 2

    /// 缓存文件放在片库的记录目录里，一条视频一个文件
    static func fileURL(for id: String) -> URL {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let safe = id.components(separatedBy: bad).joined(separator: "_")
        let trimmed = safe.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "video" : String(trimmed.prefix(60))
        return LibraryPaths.record.appendingPathComponent(name + ".segments.json")
    }

    /// 读回来。读不出来就是没有，当成空的。
    /// 版本对不上（老格式的缓存）同样当没有 —— 宁可重做，不要错的字幕。
    static func load(for id: String) -> SegmentBook {
        guard let data = try? Data(contentsOf: fileURL(for: id)),
              let book = try? JSONDecoder().decode(SegmentBook.self, from: data),
              book.version == SegmentBook.currentVersion else {
            return SegmentBook()
        }
        return book
    }

    func save(for id: String) {
        LibraryPaths.ensure()
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: SegmentBook.fileURL(for: id), options: .atomic)
    }

    /// 删掉这条视频的段缓存
    static func remove(for id: String) {
        try? FileManager.default.removeItem(at: fileURL(for: id))
    }
}

/// 把错误翻成一句用户看得懂的话。识别/下载失败时给用户看。
func yimuDescribe(_ error: Error) -> String {
    let ns = error as NSError
    let tail = "（\(ns.domain) \(ns.code)）"
    if error is CancellationError { return "已停止 \(tail)" }
    if let media = error as? MediaError {
        return (media.errorDescription ?? "媒体下载失败") + tail
    }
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

/// 一段音频从哪儿来
enum SegmentAudioSource {
    /// 本地已经下好的整个视频文件（老路：整份下载 + 按时间窗解码）
    case local(URL)
    /// HLS 之类没法整份下下来的，直接从远端地址取
    case remote(URL, headers: [String: String])
    /// 2.17：只取需要的音频字节（远端 mp4 + Range 请求 + 重封装）
    case ranged(url: URL, cookieHeader: String?, referer: String, userAgent: String, source: Mp4AudioSource)
}

/// 段引擎：负责「一段一段地译」和「按段缓存」。
@MainActor
final class SegmentEngine {

    /// 识别用的源语言
    var language: String = "en"

    /// 段号 -> 这一段的字幕（空数组 = 这段没有台词）
    private(set) var cache: [Int: [Caption]] = [:]
    /// 正在处理的段
    private(set) var running: Set<Int> = []

    /// 送去识别的块数
    private(set) var sentCount = 0
    /// 出字幕的句数
    private(set) var cueCount = 0

    /// 段缓存挂在谁身上（片库记录的 id，或者直链的 path）
    private var cacheKey: String = ""
    /// 全片多长（秒）
    private(set) var duration: Double = 0

    // MARK: - 开关

    /// 全部清掉，重新开始
    func reset() {
        cache = [:]
        running = []
        sentCount = 0
        cueCount = 0
    }

    /// 挂到某个视频上：把上次做好的段读回来（做好的段不重做）
    func attach(key: String, duration: Double) {
        cacheKey = key
        self.duration = (duration.isFinite && duration > 0) ? duration : 0
        let book = SegmentBook.load(for: key)
        if book.duration > 0 { self.duration = book.duration }
        var restored = 0
        for (raw, list) in book.segments {
            guard let index = Int(raw) else { continue }
            cache[index] = list
            restored += 1
        }
        Diagnostics.send(["stage": "segment-restore", "key": key,
                          "restored": restored, "duration": self.duration])
    }

    /// 存回磁盘（每做完一段就存一次，App 被杀掉也不丢）
    func persist() {
        guard !cacheKey.isEmpty else { return }
        var book = SegmentBook()
        book.duration = duration
        for (index, list) in cache { book.segments[String(index)] = list }
        book.save(for: cacheKey)
    }

    func setDuration(_ value: Double) {
        guard value.isFinite, value > 0 else { return }
        duration = value
    }

    /// 一共有几段
    var totalSegments: Int {
        guard duration > 0 else { return 0 }
        return Int(ceil(duration / Segment.length))
    }

    /// 已经连续备好的位置：从 0 开始一直接着有缓存的那一段的末尾
    var readyUntil: Double {
        var t: Double = 0
        while cache[Segment.index(of: t)] != nil {
            t = Segment.end(Segment.index(of: t))
        }
        return t
    }

    /// 所有段的字幕，按时间排好
    var allCues: [Caption] {
        var all: [Caption] = []
        for (_, list) in cache { all.append(contentsOf: list) }
        all.sort { $0.start < $1.start }
        return all
    }

    func begin(_ index: Int) { running.insert(index) }
    func end(_ index: Int) { running.remove(index) }

    // MARK: - 处理一段

    /// 处理一段：解出这一段的音频 -> 切成小块送去识别 -> 结果按段缓存（老路）
    func process(index: Int, from: Double, file: URL, remote: Bool,
                 headers: [String: String]) async -> [Caption] {
        let source: SegmentAudioSource = remote
            ? .remote(file, headers: headers)
            : .local(file)
        return await process(index: index, from: from, source: source)
    }

    /// 处理一段（2.17 起按来源分叉）
    func process(index: Int, from: Double, source: SegmentAudioSource) async -> [Caption] {
        let window = Segment.length
        var report: MediaDownloader.DecodeReport
        do {
            switch source {
            case .local(let file):
                report = try await MediaDownloader.decodeReport(file: file, from: from, seconds: window)
            case .remote(let url, let headers):
                report = try await MediaDownloader.decodeReport(remote: url, headers: headers,
                                                                from: from, seconds: window)
            case .ranged(let url, let cookieHeader, let referer, let userAgent, let src):
                // 只拉这一段音频自己那几个字节，回来重封装成一个小 mp4 再解
                let mp4 = try await MediaDownloader.fetchAudioOnly(url: url, cookieHeader: cookieHeader,
                                                                 referer: referer, userAgent: userAgent,
                                                                 source: src, from: from, seconds: window)
                let tmp = try MediaDownloader.writeTemp(mp4, name: "yimu-seg-\(index)")
                defer { try? FileManager.default.removeItem(at: tmp) }
                // 这个小 mp4 的 0 点 = 这一段在原片里的起点，字幕时间要按它算
                report = try await MediaDownloader.decodeReport(file: tmp, from: 0, seconds: 0,
                                                                cueBase: from,
                                                                label: "\(Int(from))s+\(Int(window))s")
            }
        } catch {
            let desc = yimuDescribe(error)
            Diagnostics.send(["stage": "decode-error", "segment": index,
                              "window": "\(Int(from))s+\(Int(window))s", "error": desc])
            // 2.25：-11880「无效的采样光标」不是「到片尾了」，是文件被截断了。
            // （真机实测：下载只下了 4/61 MB，后面的段全是这个错，
            //   结果就是「只有前面翻译了」。这种要单独报出来，别默默记成空段。）
            if desc.contains("-11880") || desc.contains("无效的采样光标") {
                Diagnostics.send(["stage": "decode-truncated", "segment": index,
                                  "window": "\(Int(from))s+\(Int(window))s", "error": desc])
            }
            // 解不出来（多半是到片尾了）也记成做过的，别一直重试
            cache[index] = []
            persist()
            return []
        }
        Diagnostics.send(["stage": "decode-done", "segment": index, "window": report.window,
                          "segments": report.segments.count, "pcmBytes": report.pcmBytes,
                          "peak": report.peak, "trackDuration": report.trackDuration,
                          "tracks": report.trackCount])
        var got: [Caption] = []
        let batchSize = 3
        var base = 0
        // 源语言先取出来（下面的并发任务里要用，别在闭包里碰 self）
        let lang = language
        while base < report.segments.count {
            if Task.isCancelled { return got }
            let end = min(base + batchSize, report.segments.count)
            let batch = Array(report.segments[base..<end])
            var jobs: [Task<(Int, DesktopResult?, String), Never>] = []
            for (offset, segment) in batch.enumerated() {
                let pcm = segment.pcm
                let i = base + offset
                jobs.append(Task {
                    do {
                        // 走排队闸门：台式机一次只认一段，并发发过去会被回 429
                        let r = try await DesktopClient.shared.speechQueued(pcm: pcm, lang: lang)
                        return (i, r, "")
                    } catch {
                        return (i, nil, "\(error)")
                    }
                })
            }
            for job in jobs {
                let (i, translated, errText) = await job.value
                if Task.isCancelled { return got }
                let segment = report.segments[i]
                let seconds = Double(segment.pcm.count / 2) / 16000.0
                sentCount += 1
                if let translated = translated {
                    if i < 8 || translated.zh.isEmpty {
                        Diagnostics.send(["stage": "speech-one", "segment": index, "index": i,
                                          "seconds": seconds, "zh": String(translated.zh.prefix(80)),
                                          "src": String(translated.source.prefix(60)),
                                          "empty": translated.zh.isEmpty])
                    }
                    if !translated.zh.isEmpty {
                        // 2.21：桌面端带回了逐句时间戳，就按句画字幕，
                        // 时间轴才对得上画面（一整块话当一条字幕会提前一大截显示）
                        if !translated.lines.isEmpty {
                            for line in translated.lines {
                                let a = segment.start + line.start
                                let b = segment.start + line.end
                                got.append(Caption(start: a, end: max(b, a + 0.05),
                                                   zh: line.zh, src: line.src))
                                cueCount += 1
                            }
                        } else {
                            got.append(Caption(start: segment.start, end: segment.end,
                                               zh: translated.zh, src: translated.source))
                            cueCount += 1
                        }
                    }
                } else {
                    Diagnostics.send(["stage": "speech-error", "segment": index, "index": i,
                                      "seconds": seconds, "error": errText])
                }
            }
            base = end
        }
        cache[index] = got
        persist()
        Diagnostics.send(["stage": "segment-done", "segment": index, "cues": got.count,
                          "cached": cache.count, "ready": readyUntil])
        return got
    }
}
