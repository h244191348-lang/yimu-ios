// 把中文字幕烧录进画面，导出一个自带字幕的 MP4。
//
// 为什么烧录而不是外挂字幕轨：外挂轨（mov_text / SRT）很多播放器根本不认，
// 烧完丢给谁都直接能看。SRT 仍然另外给一份，想用外挂字幕的人自己挑。
import AVFoundation
import UIKit

enum SubtitleExporter {

    struct Product {
        let video: URL
        let srt: URL
    }

    enum ExportError: LocalizedError {
        case noVideoTrack
        case noAudioTrack
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "这个文件里没有画面轨"
            case .noAudioTrack: return "这个文件里没有声音轨"
            case .failed(let m): return "导出失败：\(m)"
            }
        }
    }

    /// 外挂字幕文件（SRT）
    static func srtText(_ cues: [Caption]) -> String {
        var out = ""
        let sorted = cues.sorted { $0.start < $1.start }
        for (i, c) in sorted.enumerated() {
            out += "\(i + 1)\n"
            out += "\(timecode(c.start)) --> \(timecode(c.end))\n"
            out += c.zh + "\n\n"
        }
        return out
    }

    private static func timecode(_ seconds: Double) -> String {
        let ms = Int(max(0, seconds) * 1000)
        let h = ms / 3_600_000
        let m = (ms / 60_000) % 60
        let s = (ms / 1000) % 60
        let milli = ms % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, milli)
    }

    /// 烧录字幕并导出。progress 是 0~1。
    @MainActor
    static func export(video: URL, cues: [Caption], name: String,
                       progress: @escaping (Double) -> Void) async throws -> Product {
        LibraryPaths.ensure()
        let asset = AVURLAsset(url: video)
        guard let srcVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.noVideoTrack
        }
        guard let srcAudio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ExportError.noAudioTrack
        }

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(withMediaType: .audio,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportError.failed("建合成轨失败")
        }
        let duration = try await asset.load(.duration)
        let range = CMTimeRange(start: .zero, duration: duration)
        // 字幕图层的显隐动画要铺满整条时间轴，所以这里把总时长留一份（秒）
        let totalSeconds = duration.isNumeric ? max(0.1, duration.seconds) : 0.1
        try compVideo.insertTimeRange(range, of: srcVideo, at: .zero)
        try compAudio.insertTimeRange(range, of: srcAudio, at: .zero)

        // 画面尺寸：手机竖过来拍/拍歪了的片子要用 preferredTransform 摆正
        let naturalSize = try await srcVideo.load(.naturalSize)
        let transform = try await srcVideo.load(.preferredTransform)
        let upright = naturalSize.applying(transform)
        var renderSize = CGSize(width: abs(upright.width), height: abs(upright.height))
        if renderSize.width < 1 || renderSize.height < 1 {
            renderSize = CGSize(width: 640, height: 360)
        }
        // 朝向只在这里设一次：图层指令的 setTransform 把画面摆正，
        // 合成轨自己的 preferredTransform 保持默认的 identity，
        // 两个都设的话播放器会再转一次，导出来是躺的。
        //
        // instructions 数组要的是 AVVideoCompositionInstructionProtocol，
        // 满足它的只有 AVMutableVideoCompositionInstruction（Apple 官方示例那一套）。
        // 图层指令（LayerInstruction）不是协议的宿主，直接塞进数组编译不过。
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = range
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
        layerInstruction.setTransform(transform, at: .zero)
        // 新版 SDK 上是 layerInstructions（数组），没有单个 layerInstruction 这个成员
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        // instructions 的元素类型是协议，显式转一下，省得编译器在数组字面量上卡住
        videoComposition.instructions = [instruction as AVVideoCompositionInstructionProtocol]

        // 字幕层：每条字幕一张图，贴在画面底部
        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: renderSize)
        let videoLayer = CALayer()
        videoLayer.frame = parent.bounds
        parent.addSublayer(videoLayer)
        var made = 0
        for cue in cues {
            if let layer = subtitleLayer(cue: cue, renderSize: renderSize, total: totalSeconds) {
                parent.addSublayer(layer)
                made += 1
            }
        }
        Diagnostics.send(["stage": "export-layers",
                          "cues": cues.count,
                          "layers": made,
                          "width": Int(renderSize.width),
                          "height": Int(renderSize.height),
                          "total": totalSeconds,
                          "firstStart": cues.map(\.start).min() ?? -1,
                          "lastEnd": cues.map(\.end).max() ?? -1])
        videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer, in: parent)

        let base = LibraryPaths.safeFileName(name)
        let outVideo = LibraryPaths.product.appendingPathComponent(base + "-译幕.mp4")
        let outSRT = LibraryPaths.product.appendingPathComponent(base + ".srt")
        try? FileManager.default.removeItem(at: outVideo)
        try? FileManager.default.removeItem(at: outSRT)
        try? srtText(cues).write(to: outSRT, atomically: true, encoding: .utf8)

        guard let session = AVAssetExportSession(asset: composition,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            throw ExportError.failed("建导出器失败")
        }
        session.videoComposition = videoComposition
        session.shouldOptimizeForNetworkUse = true

        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                progress(min(0.99, max(0, Double(session.progress))))
            }
        }
        defer { watcher.cancel() }

        if #available(iOS 18.0, *) {
            do {
                try await session.export(to: outVideo, as: .mp4)
            } catch {
                throw ExportError.failed(error.localizedDescription)
            }
        } else {
            session.outputURL = outVideo
            session.outputFileType = .mp4
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                session.exportAsynchronously {
                    switch session.status {
                    case .completed:
                        cont.resume()
                    case .cancelled:
                        cont.resume(throwing: ExportError.failed("已取消"))
                    default:
                        let msg = session.error?.localizedDescription ?? "未知错误"
                        cont.resume(throwing: ExportError.failed(msg))
                    }
                }
            }
        }
        progress(1.0)
        // 2.28：导出完自己抽两帧验一遍，结果回传诊断
        let check = await verifyBurned(video: outVideo, cues: cues, total: totalSeconds)
        Diagnostics.send(check)
        return Product(video: outVideo, srt: outSRT)
    }

    /// 一条字幕画成一个图层：黑底白字，贴在画面底部。
    ///
    /// 2.28 修「烧完的成品里没有字幕」：
    /// 以前给图层设了 beginTime/duration，又给它挂的透明度动画设了一遍 beginTime。
    /// 图层的 beginTime 会把**挂在它上面的动画**整体往后推 —— 动画真正开始的时刻
    /// 变成 2 × cue.start，而图层只在 [start, start+span] 这段里可见，
    /// 于是除开头几条之外，全程 opacity 都停在模型值 0，一个字都画不出来。
    ///
    /// 现在图层不设 beginTime/duration，改用一条铺满整片时间轴的关键帧动画：
    /// 窗口外 opacity 0，窗口内 1，进出各淡几十毫秒。
    private static func subtitleLayer(cue: Caption, renderSize: CGSize, total: Double) -> CALayer? {
        let text = cue.zh.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let fontSize = max(16.0, renderSize.height * 0.06)
        let padX = fontSize * 0.7
        let padY = fontSize * 0.4
        let maxTextWidth = max(40.0, renderSize.width - fontSize * 2)
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: UIColor.white,
            .paragraphStyle: para
        ])
        let textBounds = attributed.boundingRect(with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                 context: nil)
        let boxSize = CGSize(width: min(maxTextWidth + padX * 2, ceil(textBounds.width) + padX * 2),
                             height: ceil(textBounds.height) + padY * 2)

        let renderer = UIGraphicsImageRenderer(size: boxSize)
        let image = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: boxSize)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: fontSize * 0.3)
            ctx.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.55).cgColor)
            ctx.cgContext.addPath(path.cgPath)
            ctx.cgContext.fillPath()
            let textRect = CGRect(x: padX, y: padY,
                                  width: boxSize.width - padX * 2,
                                  height: boxSize.height - padY * 2)
            let draw = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: UIColor.white,
                .strokeColor: UIColor.black,
                .strokeWidth: -1.5,
                .paragraphStyle: para
            ])
            draw.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        guard let cg = image.cgImage else { return nil }

        let layer = CALayer()
        layer.contents = cg
        layer.contentsGravity = .resizeAspect
        layer.contentsScale = 1
        // 2.26：原来 y = 高度的 4%，那是画面**顶部**；注释和需求都是「贴在画面底部」。
        // CALayer 默认坐标系原点在左上、y 向下，所以底部要减掉自身高度再留边。
        let bottomMargin = max(8.0, renderSize.height * 0.04)
        layer.frame = CGRect(x: (renderSize.width - boxSize.width) / 2,
                             y: max(4, renderSize.height - boxSize.height - bottomMargin),
                             width: boxSize.width,
                             height: boxSize.height)

        // 显隐窗口：整条时间轴上的关键帧 —— 窗口外 0，窗口内 1
        let start = max(0, cue.start)
        let end = min(total, cue.end)
        guard end - start >= 0.02 else { return nil }
        let fade = min(0.08, (end - start) / 2)

        var times: [Double] = []
        var values: [Double] = []
        if start > 0 {
            times.append(0); values.append(0)
            let rampIn = start - fade
            if rampIn > 0 { times.append(rampIn); values.append(0) }
            times.append(start); values.append(1)
        } else {
            times.append(0); values.append(1)
        }
        times.append(end); values.append(1)
        if end < total {
            let rampOut = end + fade
            if rampOut < total { times.append(rampOut); values.append(0) }
            times.append(total); values.append(0)
        }

        // 归一化成 keyTimes：必须严格递增，重复的点会让 CA 把整条动画丢掉
        var keyTimes: [NSNumber] = []
        var keyValues: [NSNumber] = []
        var last = -1.0
        for (t, v) in zip(times, values) {
            let n = min(1, max(0, t / total))
            if n <= last { continue }
            last = n
            keyTimes.append(NSNumber(value: n))
            keyValues.append(NSNumber(value: v))
        }
        guard keyTimes.count >= 2, keyTimes.count == keyValues.count else { return nil }

        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = keyValues
        anim.keyTimes = keyTimes
        anim.beginTime = AVCoreAnimationBeginTimeAtZero
        anim.duration = total
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        layer.opacity = 0
        layer.add(anim, forKey: "yimu.subtitle")
        return layer
    }

    /// 导出完自己验一遍：抽两帧 —— 一帧落在某条字幕的窗口里，一帧落在没字幕的空隙，
    /// 量画面底部那条带子里的白字 / 黑底比例。
    /// 字幕是白字压半透明黑底，两帧差得开才说明真的烧进去了。
    /// 只回传诊断，不影响导出本身；动画要是没生效，这里会当场报 ok=false。
    private static func verifyBurned(video: URL, cues: [Caption], total: Double) async -> [String: Any] {
        var out: [String: Any] = ["stage": "export-verify"]
        let usable = cues
            .filter { $0.end - $0.start >= 0.4 && $0.start >= 0 && $0.end <= total }
            .sorted { $0.start < $1.start }
        guard let cue = usable.first else {
            out["ok"] = false
            out["why"] = "no-usable-cue"
            return out
        }
        let onTime = cue.start + (cue.end - cue.start) / 2

        // 找一段没字幕的空隙：第一句之前，或者两句之间
        var offTime = -1.0
        if let first = usable.first, first.start > 1.0 {
            offTime = first.start / 2
        } else if usable.count > 1 {
            for i in 0..<(usable.count - 1) {
                let gap = usable[i + 1].start - usable[i].end
                if gap >= 0.8 { offTime = usable[i].end + gap / 2; break }
            }
        }
        guard offTime >= 0 else {
            out["ok"] = false
            out["why"] = "no-gap"
            return out
        }

        let asset = AVURLAsset(url: video)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)

        func bandStats(_ t: Double) async -> [String: Double]? {
            let time = CMTime(seconds: t, preferredTimescale: 600)
            guard let (cg, _) = try? await gen.image(at: time) else { return nil }
            let bandH = max(2, Int(Double(cg.height) * 0.18))
            guard let band = cg.cropping(to: CGRect(x: 0, y: cg.height - bandH,
                                                    width: cg.width, height: bandH)) else { return nil }
            let w = 160
            let h = max(2, Int(Double(w) * Double(band.height) / Double(max(1, band.width))))
            let bytes = w * h * 4
            let buf = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 1)
            defer { buf.deallocate() }
            buf.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
            guard let ctx = CGContext(data: buf, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.draw(band, in: CGRect(x: 0, y: 0, width: w, height: h))
            let px = buf.bindMemory(to: UInt8.self, capacity: bytes)
            var white = 0
            var dark = 0
            var sum = 0
            for i in stride(from: 0, to: bytes, by: 4) {
                let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
                if r > 215 && g > 215 && b > 215 { white += 1 }
                if r < 70 && g < 70 && b < 70 { dark += 1 }
                sum += (r + g + b) / 3
            }
            let n = Double(w * h)
            return ["white": Double(white) / n, "dark": Double(dark) / n, "mean": Double(sum) / n]
        }

        guard let on = await bandStats(onTime), let off = await bandStats(offTime) else {
            out["ok"] = false
            out["why"] = "frame-failed"
            return out
        }
        let whiteOn = on["white"] ?? 0
        let whiteOff = off["white"] ?? 0
        let darkOn = on["dark"] ?? 0
        let darkOff = off["dark"] ?? 0
        out["onTime"] = onTime
        out["offTime"] = offTime
        out["whiteOn"] = whiteOn
        out["whiteOff"] = whiteOff
        out["darkOn"] = darkOn
        out["darkOff"] = darkOff
        out["meanOn"] = on["mean"] ?? 0
        out["meanOff"] = off["mean"] ?? 0
        out["ok"] = (whiteOn - whiteOff > 0.005) || (whiteOn > 0.02) || (darkOn - darkOff > 0.03)
        return out
    }
}
