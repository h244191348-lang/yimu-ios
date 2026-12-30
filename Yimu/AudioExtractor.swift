// 从远程视频里读音频并切成小段。
// 用 AVAssetReader 直接读成 16 kHz 单声道 Int16（系统帮我们重采样），
// 再按声音停顿断句，每段 1.2~8 秒，正好是台式机接口允许的长度。
import AVFoundation
import Foundation

struct AudioSegment {
    let start: Double
    let end: Double
    let pcm: Data
}

enum AudioError: LocalizedError {
    case noAudio
    case readerFailed

    var errorDescription: String? {
        switch self {
        case .noAudio: return "这个视频没有可读的音轨"
        case .readerFailed: return "读不出音轨，换一个视频试试"
        }
    }
}

enum AudioExtractor {
    static let sampleRate: Double = 16000
    static let blockSeconds: Double = 12
    static let minSegment: Double = 1.2
    static let maxSegment: Double = 8.0
    private static let frameSize = 320          // 20 ms
    private static let frameSeconds = 0.02

    /// 把一整段 16k 单声道 PCM 切成能送去识别的小段（2.9 的原生下载路线用）
    static func segment(pcm: Data, start: Double = 0) -> [AudioSegment] {
        split(pcm: pcm, start: start)
    }

    /// PCM 的峰值（0~1）。用来判断解出来的到底是声音还是一片零。
    static func peak(pcm: Data) -> Double {
        let samples = pcm.count / 2
        guard samples > 0 else { return 0 }
        var best: Double = 0
        pcm.prefix(samples * 2).withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Int16.self)
            for v in values {
                let a = abs(Double(v)) / 32768.0
                if a > best { best = a }
            }
        }
        return best
    }

    /// 读 [start, start+seconds) 这一段音频，切成若干可送去识别的小段。
    ///
    /// - Parameters:
    ///   - cookies: 网页里已有的 Cookie。有些站的音轨要登录态才给。
    ///   - referer: 页面地址。很多站有防盗链，媒体请求不带 Referer 就被拒。
    ///   - userAgent: 页面自己的浏览器 UA。有些 CDN 会按 UA 判断是不是真实浏览器。
    static func segments(url: URL, from start: Double, seconds: Double,
                         cookies: [HTTPCookie] = [], referer: String = "",
                         userAgent: String = "") async throws -> [AudioSegment] {
        // 页面里已有的 Cookie 也放一份进共享存储，部分站点走这条
        for cookie in cookies {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
        // AVURLAsset 默认不带自定义头，媒体请求会缺 Referer / 浏览器 UA。
        // 这两个键是私有键（侧载不涉及 App Store 审核），字符串字面量写法在
        // Swift 里可用；带上以后防盗链的站也能取到音轨。
        var headers: [String: String] = [:]
        if !referer.isEmpty { headers["Referer"] = referer }
        if !userAgent.isEmpty { headers["User-Agent"] = userAgent }
        var options: [String: Any] = [:]
        if !headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        if !cookies.isEmpty { options["AVURLAssetHTTPCookiesKey"] = cookies }
        let asset = AVURLAsset(url: url, options: options.isEmpty ? nil : options)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw AudioError.noAudio }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else { throw AudioError.readerFailed }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                       duration: CMTime(seconds: seconds, preferredTimescale: 600))
        guard reader.startReading() else { throw reader.error ?? AudioError.readerFailed }

        var pcm = Data()
        pcm.reserveCapacity(Int(seconds * sampleRate) * 2)
        while reader.status == .reading, let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return [] }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            // CMBlockBuffer 没有 dataPointer 属性，用 C 函数把字节拷出来
            var chunk = Data(count: length)
            let copied = chunk.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
                guard let dst = raw.baseAddress else { return false }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: dst) == 0
            }
            guard copied else { continue }
            pcm.append(chunk)
        }
        if reader.status == .failed { throw reader.error ?? AudioError.readerFailed }
        return split(pcm: pcm, start: start)
    }

    // MARK: - 断句

    private static func split(pcm: Data, start: Double) -> [AudioSegment] {
        let samples = pcm.count / 2
        guard samples >= frameSize else { return [] }
        var values = [Int16](repeating: 0, count: samples)
        pcm.prefix(samples * 2).withUnsafeBytes { raw in
            // UnsafeRawBufferPointer.bindMemory 只吃 to:，元素个数由字节数自动算
            values = Array(raw.bindMemory(to: Int16.self))
        }
        let frameCount = samples / frameSize
        var energy = [Double](repeating: 0, count: frameCount)
        for f in 0..<frameCount {
            var sum = 0.0
            let base = f * frameSize
            for i in 0..<frameSize {
                let v = Double(values[base + i])
                sum += v * v
            }
            energy[f] = sqrt(sum / Double(frameSize))
        }
        let sorted = energy.sorted()
        let p85 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.85))]
        let threshold = max(38.0, min(420.0, p85 * 0.09))

        // 有声帧连成段，间隔 0.4 秒以内的静音不断开
        var voiced = [Bool](repeating: false, count: frameCount)
        for f in 0..<frameCount { voiced[f] = energy[f] > threshold }
        var runs: [(Int, Int)] = []
        var i = 0
        while i < frameCount {
            if voiced[i] {
                var j = i
                var quiet = 0
                while j < frameCount {
                    if voiced[j] {
                        quiet = 0
                    } else {
                        quiet += 1
                        if quiet > 20 { break }
                    }
                    j += 1
                }
                runs.append((i, max(i + 1, j - quiet)))
                i = max(j, i + 1)
            } else {
                i += 1
            }
        }
        // 合并间隔不超过 0.4 秒的两段
        var merged: [(Int, Int)] = []
        for run in runs {
            if let last = merged.last, run.0 - last.1 <= 20 {
                merged[merged.count - 1] = (last.0, run.1)
            } else {
                merged.append(run)
            }
        }
        // 太长的在中间最安静处切开，并且保证每段不超过 8 秒
        // （台式机 /speech 只收 0.5~8 秒的 PCM，超了直接回 400）
        let maxFrames = Int(maxSegment / frameSeconds)
        var cut: [(Int, Int)] = []
        for run in merged {
            var s = run.0
            let e = run.1
            while e - s > maxFrames {
                let mid = s + maxFrames / 2
                let window = min(60, maxFrames / 4)
                var best = s + maxFrames
                var bestValue = Double.greatestFiniteMagnitude
                let low = max(s + 1, mid - window)
                let high = min(s + maxFrames, mid + window)
                if low < high {
                    for f in low..<high where energy[f] < bestValue {
                        bestValue = energy[f]
                        best = f
                    }
                }
                cut.append((s, best))
                s = best
            }
            if e > s { cut.append((s, e)) }
        }
        // 相邻的段能并就并，合并后仍然不许超过 8 秒
        var usable: [(Int, Int)] = []
        for run in cut {
            if let last = usable.last, run.1 - last.0 <= maxFrames {
                usable[usable.count - 1] = (last.0, run.1)
            } else {
                usable.append(run)
            }
        }
        // 太短的并进相邻段；并不进去又不足 0.5 秒的就丢掉
        let minFrames = Int(minSegment / frameSeconds)
        let hardMinFrames = 25                      // 0.5 秒
        var final: [(Int, Int)] = []
        for run in usable {
            if run.1 - run.0 >= minFrames {
                final.append(run)
                continue
            }
            if let last = final.last, run.1 - last.0 <= maxFrames {
                final[final.count - 1] = (last.0, run.1)
            } else if run.1 - run.0 >= hardMinFrames {
                final.append(run)
            }
        }

        var result: [AudioSegment] = []
        for (s, e) in final {
            let from = s * frameSize
            let to = min(samples, e * frameSize)
            guard to - from >= frameSize else { continue }
            let byteCount = (to - from) * 2
            var chunk = Data(count: byteCount)
            chunk.withUnsafeMutableBytes { dstRaw in
                values.withUnsafeBytes { srcRaw in
                    guard let dst = dstRaw.baseAddress,
                          let src = srcRaw.baseAddress else { return }
                    // 每个 Int16 占 2 字节，from 是采样点下标 → 字节偏移 = from * 2
                    memcpy(dst, src.advanced(by: from), byteCount)
                }
            }
            result.append(AudioSegment(start: start + Double(from) / sampleRate,
                                       end: start + Double(to) / sampleRate,
                                       pcm: chunk))
        }
        return result
    }
}
