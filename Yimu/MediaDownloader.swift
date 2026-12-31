// 原生侧把视频文件拉下来再解码音轨（页面内收音用不了时的兜底）。
//
// 为什么不用 AVURLAsset 直接读远端地址：
//   1. 防盗链的站要求 Referer / 浏览器 UA / Cookie，AVURLAsset 那套私有键不好排查；
//   2. 出了错只会给一个 -11838「操作已停止」，看不出到底 403 还是超时。
// 用 URLSession 自己发请求，状态码、响应头、每个字节都能拿到，出了问题看得见。
//
// 2.17 新增：只取音。
//   不再等整个视频（47 MB）下完才开始译字幕：
//   先 Range 拉头尾拿到 moov（采样表），算出「这一段音频在文件的哪几个字节」，
//   只拉那几个字节回来重封装成一个小 mp4，AVAssetReader 照样能解。
//   服务器不支持 Range、或者 moov 拿不到，就退回整份下载（原来的路）。
import AVFoundation
import Foundation

enum MediaError: LocalizedError {
    case http(Int, String)
    case noAudioTrack
    case empty
    case rangeIgnored(Int)

    var errorDescription: String? {
        switch self {
        case .http(let code, let text): return "媒体服务器回了 \(code)：\(text)"
        case .noAudioTrack: return "下下来的文件里没有音轨（可能 moov 在文件末尾）"
        case .empty: return "媒体服务器没给内容"
        case .rangeIgnored(let code): return "服务器不理分段请求（回了 \(code)）"
        }
    }
}

enum MediaDownloader {

    struct FetchResult {
        let data: Data
        let status: Int
        let headers: [String: String]
        let totalLength: Int64?
    }

    /// 拉一段媒体。range 给 nil 就是整份下载。
    static func fetch(url: URL,
                      cookies: [HTTPCookie],
                      referer: String,
                      userAgent: String,
                      range: ClosedRange<Int64>? = nil) async throws -> FetchResult {
        // Cookie 只带媒体域名自己的
        let host = url.host ?? ""
        let mine = cookies.filter { $0.domain.contains(host) || host.contains($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
        let cookieHeader = mine.isEmpty ? nil : mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return try await fetchRaw(url: url, cookieHeader: cookieHeader,
                                 referer: referer, userAgent: userAgent, range: range)
    }

    /// 并发拉用的底层版本：Cookie 已经拼成字符串，方便塞进并发任务里传。
    static func fetchRaw(url: URL,
                         cookieHeader: String?,
                         referer: String,
                         userAgent: String,
                         range: ClosedRange<Int64>? = nil) async throws -> FetchResult {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !userAgent.isEmpty { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }
        // 不发 Origin：很多 CDN（BunnyCDN 就是）见到 Origin 就 403
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MediaError.empty }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers["\(k)"] = "\(v)"
        }
        var total: Int64? = nil
        if let cr = headers.first(where: { $0.key.lowercased() == "content-range" })?.value {
            // bytes 0-2097151/12345678
            if let slash = cr.lastIndex(of: "/") {
                total = Int64(cr[cr.index(after: slash)...])
            }
        }
        if http.statusCode < 200 || http.statusCode >= 300 {
            let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw MediaError.http(http.statusCode, snippet.replacingOccurrences(of: "\n", with: " "))
        }
        return FetchResult(data: data, status: http.statusCode, headers: headers, totalLength: total)
    }

    /// 2.25：只问文件到底多大（HEAD），不拉正文。
    ///
    /// 用来验「本地那份是不是完整的」—— 下载被打断时留下半截文件，
    /// 复用它就只有前面几段解得出声音（真机实测：61 MB 的片子只下了 4 MB）。
    /// 服务器不支持 HEAD 就返回 nil，调用方按「查不到」处理。
    static func contentLength(url: URL,
                              cookieHeader: String?,
                              referer: String,
                              userAgent: String) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        if !userAgent.isEmpty { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode < 400 else { return nil }
        let len = http.expectedContentLength
        return len > 0 ? len : nil
    }

    /// 一批并发拉。返回按 offset 升序排好的 [(offset, data)]。
    /// 服务器不理 Range（回 200 而不是 206）就抛错，让调用方退回单流。
    static func fetchBatch(url: URL,
                           cookieHeader: String?,
                           referer: String,
                           userAgent: String,
                           ranges: [ClosedRange<Int64>]) async throws -> [(Int64, Data)] {
        let parts = try await withThrowingTaskGroup(of: (Int64, Data).self) { group -> [(Int64, Data)] in
            for r in ranges {
                group.addTask {
                    let res = try await fetchRaw(url: url, cookieHeader: cookieHeader,
                                                referer: referer, userAgent: userAgent, range: r)
                    guard res.status == 206 else { throw MediaError.rangeIgnored(res.status) }
                    return (r.lowerBound, res.data)
                }
            }
            var out: [(Int64, Data)] = []
            for try await item in group { out.append(item) }
            return out
        }
        return parts.sorted { $0.0 < $1.0 }
    }

    // MARK: - 2.17：只取音（不下整个视频）

    /// 探测：这个源能不能「只取音」。
    ///
    /// 需要两件事：
    ///   1. 服务器支持 Range（能只要文件的某几个字节）；
    ///   2. 能拿到 moov（采样表都在 moov 里）—— 大多数 mp4 的 moov 在文件末尾，
    ///      所以先拉头（faststart 的站点一次就够），不行再拉尾。
    static func probeAudioSource(url: URL,
                                 cookieHeader: String?,
                                 referer: String,
                                 userAgent: String) async throws -> Mp4AudioSource {
        let headSize: Int64 = 512 * 1024
        let head = try await fetchRaw(url: url, cookieHeader: cookieHeader,
                                      referer: referer, userAgent: userAgent,
                                      range: 0...(headSize - 1))
        let ftyp = Mp4Parser.ftypBox(in: head.data)

        // 服务器不理 Range（回 200 而不是 206）的话，后面每一段都拿不到
        // 「只要那几个字节」，这条路根本走不通 —— 直接报错退回整份下载。
        // （要是这里硬着头皮走下去，每一段都会被当成空段，字幕全空还看不出原因。）
        guard head.status == 206 else { throw MediaError.rangeIgnored(head.status) }

        // 头部里就有 moov（faststart）
        if let moov = Mp4Parser.findMoovInHead(head.data),
           moov.start + moov.totalSize <= head.data.count {
            let body = head.data.subdata(in: moov.bodyStart..<(moov.bodyStart + moov.bodySize))
            if let track = try? Mp4Parser.parseMoov(body) {
                return Mp4AudioSource(track: track, ftyp: ftyp)
            }
        }

        // moov 在文件末尾：拉尾部
        guard let total = head.totalLength, total > 0 else { throw Mp4Error.moovNotFound }
        let tailSize = min(total, Int64(512 * 1024))
        let tailStart = total - tailSize
        let tail = try await fetchRaw(url: url, cookieHeader: cookieHeader,
                                      referer: referer, userAgent: userAgent,
                                      range: tailStart...(total - 1))
        guard tail.status == 206 else { throw MediaError.rangeIgnored(tail.status) }
        guard let found = Mp4Parser.findMoovInTail(tail.data) else { throw Mp4Error.moovNotFound }

        var moovBytes: Data
        if found.headerIndex + found.totalSize <= tail.data.count {
            moovBytes = tail.data.subdata(in: found.headerIndex..<(found.headerIndex + found.totalSize))
        } else {
            // moov 比尾部缓冲还大（长片子的采样表很大）：按算出来的位置精确再拉一次
            let s = tailStart + Int64(found.headerIndex)
            let r = try await fetchRaw(url: url, cookieHeader: cookieHeader,
                                       referer: referer, userAgent: userAgent,
                                       range: s...(s + Int64(found.totalSize) - 1))
            guard r.status == 206 else { throw MediaError.rangeIgnored(r.status) }
            moovBytes = r.data
        }
        guard let body = Mp4Parser.body(ofBox: moovBytes) else { throw Mp4Error.moovNotFound }
        let track = try Mp4Parser.parseMoov(body)
        return Mp4AudioSource(track: track, ftyp: ftyp)
    }

    /// 只取 [from, from+seconds) 这段音频，重封装成一个能解码的小 mp4
    static func fetchAudioOnly(url: URL,
                               cookieHeader: String?,
                               referer: String,
                               userAgent: String,
                               source: Mp4AudioSource,
                               from: Double,
                               seconds: Double) async throws -> Data {
        let track = source.track
        guard let range = track.range(from: from, seconds: seconds) else { throw Mp4Error.badRange }
        let idx = track.sampleIndices(from: from, seconds: seconds)
        guard !idx.isEmpty else { throw Mp4Error.badRange }
        let res = try await fetchRaw(url: url, cookieHeader: cookieHeader,
                                     referer: referer, userAgent: userAgent,
                                     range: range.offset...(range.end - 1))
        guard res.status == 206 else { throw MediaError.rangeIgnored(res.status) }
        return try Mp4Remuxer.build(ftyp: source.ftyp, track: track, sampleIndices: idx,
                                    payload: res.data, payloadBase: range.offset)
    }

    /// 把下到的字节写成一个临时文件
    static func writeTemp(_ data: Data, name: String = "yimu-media") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("\(name)-\(Int(Date().timeIntervalSince1970)).mp4")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// 解码结果里带上诊断信息：出了多少 PCM、峰值多大、轨道有多长
    struct DecodeReport {
        let segments: [AudioSegment]
        let pcmBytes: Int
        let peak: Double
        let trackDuration: Double
        let trackCount: Int
        let window: String
    }

    /// 从文件里读出音轨，切成能送去识别的小段
    static func decodeAudio(file: URL, from start: Double = 0, seconds: Double = 0) async throws -> [AudioSegment] {
        try await decodeReport(file: file, from: start, seconds: seconds).segments
    }

    /// 和 decodeAudio 一样，但把诊断信息一并带回来
    ///
    /// - cueBase: 文件时间轴的 0 点对应原片的第几秒。
    ///   「只取音」重封装出来的小 mp4，0 点就是这一段在原片里的起点，
    ///   字幕时间要按这个基准算，不然字幕会整体偏移 30 秒。
    static func decodeReport(file: URL, from start: Double = 0, seconds: Double = 0,
                              cueBase: Double? = nil, label: String? = nil) async throws -> DecodeReport {
        try await decodeReport(asset: AVURLAsset(url: file), from: start, seconds: seconds,
                               cueBase: cueBase, label: label)
    }

    /// 直接从远端地址取音（HLS 之类没法整份下下来的）。
    /// headers 带上浏览器的 UA / Referer / Cookie，防盗链的站要靠这些。
    static func decodeReport(remote url: URL,
                             headers: [String: String],
                             from start: Double = 0,
                             seconds: Double = 0) async throws -> DecodeReport {
        var options: [String: Any] = [:]
        if !headers.isEmpty {
            // AVURLAsset 认这个私有键来带请求头（带防盗链的站必须有 UA/Referer）
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        return try await decodeReport(asset: AVURLAsset(url: url, options: options), from: start, seconds: seconds)
    }

    private static func decodeReport(asset: AVURLAsset, from start: Double, seconds: Double,
                                     cueBase: Double? = nil, label: String? = nil) async throws -> DecodeReport {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw MediaError.noAudioTrack }
        var trackDuration = 0.0
        if let range = try? await track.load(.timeRange) {
            trackDuration = range.duration.seconds
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: AudioExtractor.sampleRate,
            AVNumberOfChannelsKey: 1
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else { throw MediaError.noAudioTrack }
        reader.add(output)
        if seconds > 0 {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                           duration: CMTime(seconds: seconds, preferredTimescale: 600))
        }
        guard reader.startReading() else { throw reader.error ?? MediaError.noAudioTrack }
        var pcm = Data()
        while reader.status == .reading, let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return DecodeReport(segments: [], pcmBytes: 0, peak: 0, trackDuration: trackDuration, trackCount: tracks.count, window: label ?? windowText(start, seconds)) }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            var chunk = Data(count: length)
            let copied = chunk.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
                guard let dst = raw.baseAddress else { return false }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: dst) == 0
            }
            guard copied else { continue }
            pcm.append(chunk)
        }
        if reader.status == .failed { throw reader.error ?? MediaError.noAudioTrack }
        let peak = AudioExtractor.peak(pcm: pcm)
        // 2.22：整块 30 秒一次识别。
        //
        // 以前这里用 VAD 把窗口切成 <=8 秒的小块，一块一个识别请求：
        //   · 句子被拦腰截断 —— whisper 只看得到半句话，识别质量掉一截
        //     （「But every time.」+「time you checkin' out.」），时间戳也跟着偏；
        //   · 整片 147 个请求，每个都要重新加载 148MB 模型，慢得要命。
        // 现在：VAD 只当「有人声吗」的门卫（静音窗口直接跳过，不发请求），
        // 有声音就把整段 30 秒原样送去 —— whisper 自己会跳过静音，
        // 句子完整、逐句时间戳连续（实测 60 秒跨窗也连续）。
        let base = cueBase ?? start
        let vad = AudioExtractor.segment(pcm: pcm, start: base)
        let span = Double(pcm.count / 2) / 16000.0
        var segments: [AudioSegment]
        if !vad.isEmpty && span <= 31.0 {
            segments = [AudioSegment(start: base, end: base + span, pcm: pcm)]
        } else {
            segments = vad
        }
        return DecodeReport(segments: segments, pcmBytes: pcm.count, peak: peak,
                             trackDuration: trackDuration, trackCount: tracks.count,
                             window: label ?? windowText(start, seconds))
    }

    private static func windowText(_ start: Double, _ seconds: Double) -> String {
        seconds > 0 ? "\(Int(start))s+\(Int(seconds))s" : "整段"
    }
}
