// 一句一条字幕。
//
// whisper 的一个时间段里经常塞 2~4 句话，比如：
//   「只是为了确保你不是在装模作样。开始抚摸吧。不要试图控制自己的节奏。」
// 2.21 起我们把「一个时间段」当成「一条字幕」，于是这几句话在同一帧一起冒出来，
// 表现就是「一下出现很多句子在一个画面里」。
// 这里按句末标点把一段话切成一句一条，时间按字数摊开；
// 顺手把相邻字幕的时间重叠削平（whisper 偶尔会给重叠的时间段，
// 重叠时导出成品会把两条字幕叠在同一个位置）。
import Foundation

enum CaptionSplitter {

    /// 句子结束符（中文 + 英文）
    private static let enders: Set<Character> = ["。", "！", "？", "；", "…", "!", "?", ";"]
    /// 紧跟在句末的收尾符号，要跟着上一句走，别切到下一句头上
    private static let closers: Set<Character> = ["」", "』", "”", "’", "）", "》", "】", "\"", "'"]
    /// 一句话超过这么多个字，就再按逗号切一刀（太长的字幕一行放不下）
    private static let longSentence = 30

    /// 把一组字幕切成「一句一条」。
    /// 已经是单句的保持原样 —— 可以重复调用。
    static func split(_ cues: [Caption]) -> [Caption] {
        var out: [Caption] = []
        for c in cues {
            let pieces = sentences(of: c.zh)
            guard pieces.count > 1 else {
                out.append(c)
                continue
            }
            let srcs = splitSrc(c.src, pieces: pieces.count)
            // 时间按字数摊开；每句权重 +3，免得特别短的那句一闪而过
            let weights = pieces.map { Double(max(1, $0.count) + 3) }
            let total = weights.reduce(0, +)
            let span = max(0.05, c.end - c.start)
            var t = c.start
            for i in pieces.indices {
                let d = span * weights[i] / total
                let end = (i == pieces.count - 1) ? c.end : min(c.end, t + d)
                out.append(Caption(start: t,
                                   end: max(t + 0.05, end),
                                   zh: pieces[i],
                                   src: srcs[i]))
                t = end
            }
        }
        return flatten(out)
    }

    /// 把重叠的时间段削平：前一条的结束不许超过后一条的开始。
    /// 不削的话导出成品时两条字幕会叠在同一个位置。
    private static func flatten(_ cues: [Caption]) -> [Caption] {
        guard cues.count > 1 else { return cues }
        var sorted = cues.sorted { $0.start < $1.start }
        for i in 0..<(sorted.count - 1) {
            let next = sorted[i + 1]
            if sorted[i].end > next.start {
                let end = max(sorted[i].start + 0.15, next.start)
                sorted[i] = Caption(start: sorted[i].start, end: end,
                                    zh: sorted[i].zh, src: sorted[i].src)
            }
        }
        return sorted
    }

    /// 按句末标点切句。收尾的引号/括号跟上一句；太短的碎片并回上一句。
    private static func sentences(of text: String) -> [String] {
        let chars = Array(text)
        var raw: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            current.append(ch)
            i += 1
            var isEnd = enders.contains(ch)
            // 英文句点：小数点（3.5）不算句末
            if ch == "." {
                let prev = i >= 2 ? chars[i - 2] : " "
                let next: Character = i < chars.count ? chars[i] : " "
                isEnd = !(prev.isNumber && next.isNumber)
            }
            if isEnd {
                while i < chars.count, closers.contains(chars[i]) {
                    current.append(chars[i])
                    i += 1
                }
                raw.append(current)
                current = ""
            }
        }
        if !current.isEmpty { raw.append(current) }

        var merged: [String] = []
        for p in raw {
            let trimmed = p.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let last = merged.last, trimmed.count < 3 {
                merged[merged.count - 1] = last + p
            } else {
                merged.append(p)
            }
        }

        // 太长的句子再按逗号切一刀
        var out: [String] = []
        for p in merged {
            if p.count <= longSentence {
                out.append(p)
                continue
            }
            let parts = p.split(separator: ",", omittingEmptySubsequences: false)
                .flatMap { $0.split(separator: "，", omittingEmptySubsequences: false) }
                .map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard parts.count > 1 else {
                out.append(p)
                continue
            }
            var chunk = ""
            for part in parts {
                if chunk.isEmpty {
                    chunk = part
                } else if (chunk.count + part.count) <= longSentence || chunk.count < 8 {
                    chunk += "，" + part
                } else {
                    out.append(chunk)
                    chunk = part
                }
            }
            if !chunk.isEmpty { out.append(chunk) }
        }
        return out
    }

    /// 英文原句对不上中文句数时，按比例分过去。
    private static func splitSrc(_ src: String, pieces: Int) -> [String] {
        if src.isEmpty { return Array(repeating: "", count: pieces) }
        let parts = sentences(of: src)
        if parts.count == pieces { return parts }
        var out = Array(repeating: "", count: pieces)
        for (i, p) in parts.enumerated() {
            let idx = min(pieces - 1, Int(Double(i) * Double(pieces) / Double(max(1, parts.count))))
            out[idx] = out[idx].isEmpty ? p : (out[idx] + " " + p)
        }
        return out
    }
}
