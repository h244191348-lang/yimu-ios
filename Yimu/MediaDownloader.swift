// 原生侧把视频文件拉下来再解码音轨（页面内收音用不了时的兜底）。
//
// 为什么不用 AVURLAsset 直接读远端地址：
//   1. 防盗链的站要求 Referer / 浏览器 UA / Cookie，AVURLAsset 那套私有键不好排查；
//   2. 出了错只会给一个 -11838「操作已停止」，看不出到底 403 还是超时。
// 用 URLSession 自己发请求，状态码、响应头、每个字节都能拿到，出了问题看得见。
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
    static func decodeReport(file: URL, from start: Double = 0, seconds: Double = 0) async throws -> DecodeReport {
        try await decodeReport(asset: AVURLAsset(url: file), from: start, seconds: seconds)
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

    private static func decodeReport(asset: AVURLAsset, from start: Double, seconds: Double) async throws -> DecodeReport {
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
            if Task.isCancelled { reader.cancelReading(); return DecodeReport(segments: [], pcmBytes: 0, peak: 0, trackDuration: trackDuration, trackCount: tracks.count, window: windowText(start, seconds)) }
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
        let segments = AudioExtractor.segment(pcm: pcm, start: start)
        return DecodeReport(segments: segments, pcmBytes: pcm.count, peak: peak,
                             trackDuration: trackDuration, trackCount: tracks.count,
                             window: windowText(start, seconds))
    }

    private static func windowText(_ start: Double, _ seconds: Double) -> String {
        seconds > 0 ? "\(Int(start))s+\(Int(seconds))s" : "整段"
    }
}
