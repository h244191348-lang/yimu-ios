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
        for cue in cues {
            if let layer = subtitleLayer(cue: cue, renderSize: renderSize) {
                parent.addSublayer(layer)
            }
        }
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
        return Product(video: outVideo, srt: outSRT)
    }

    /// 一条字幕画成一个图层：黑底白字，贴在画面底部
    private static func subtitleLayer(cue: Caption, renderSize: CGSize) -> CALayer? {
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

        // 显隐窗口：图层的时间范围决定它什么时候出现，模型透明度 0 = 窗口外看不见
        let begin = AVCoreAnimationBeginTimeAtZero + max(0, cue.start)
        let span = max(0.05, cue.end - cue.start)
        layer.beginTime = begin
        layer.duration = span
        layer.opacity = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.beginTime = begin
        fade.duration = min(0.2, span)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "yimu.subtitle")
        return layer
    }
}
