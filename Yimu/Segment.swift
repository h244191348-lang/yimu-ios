// 段（part）—— 译幕处理与缓存的单位。
//
// 跟 WatchTranslate 的做法对齐：把视频按固定长度切成段，
// 一次处理一段，处理完就把这一段的字幕带时间轴缓存下来。
// 播放的时候永远保持「当前段 + 后面几段」已经备好，
// 拖进度条也不重做已经做完的段。
//
// 为什么按段而不是「一口气解一大段」：
//   · 一段 30 秒 ≈ 识别一次的时间量，做完一段画面就往前走了一段，
//     字幕延迟是稳定的，不会像之前那样越落越远；
//   · 缓存的粒度小，seek 之后只要补新位置的段就行；
//   · 某一段没声音（音乐、沉默）就记成空段，不影响别的段。
import Foundation

enum Segment {
    /// 一段 30 秒
    static let length: Double = 30

    /// 时间 → 段号
    static func index(of time: Double) -> Int {
        guard time.isFinite, time > 0 else { return 0 }
        return Int(time / length)
    }

    /// 这一段的起始时间（文件里的时间）
    static func start(_ index: Int) -> Double {
        Double(index) * length
    }

    /// 这一段的结束时间
    static func end(_ index: Int) -> Double {
        Double(index + 1) * length
    }
}
