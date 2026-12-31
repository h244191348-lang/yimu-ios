// mp4 采样表解析 + 时间窗 -> 字节区间的换算 —— 2.17 的地基。
//
// 为什么需要它：
//   以前译幕是「整份下载 → 按时间窗解码」。一个 47 MB 的视频，为了译出前 30 秒
//   的字幕，得先把 47 MB 全下完（慢，还费流量）。
//   实际上音轨只占文件的一小部分，而 mp4 的采样表（stbl）能算出
//   「哪一段音频落在文件的哪个字节」，于是只用 Range 请求那几百 KB 就够了。
//
// 怎么用：
//   1. Range 拉文件头 + 文件尾，找到 moov（采样表都在 moov 里）；
//   2. Mp4Parser.parseMoov 解析出音频轨的 sample 表；
//   3. track.range(from:seconds:) 算出这段时间对应的字节区间；
//   4. 只拉那个区间，交给 Mp4Remuxer 重封装，AVAssetReader 就能解。
//
// 盒结构速查（ISO/IEC 14496-12）：
//   ftyp | moov | mdat
//   moov/trak/mdia/hdlr          轨道类型（soun=音频 vide=视频）
//   moov/trak/mdia/mdhd          timescale + duration
//   moov/trak/mdia/minf/stbl/
//       stts  每段连续 sample 的个数 + 时长增量   → 时间轴
//       stsc  chunk 到 sample 描述的映射          → chunk 怎么拆 sample
//       stsz  每个 sample 的大小（或统一大小）
//       stco / co64  每个 chunk 在文件里的字节偏移
//       stsd  音频采样描述（AAC 的配置在这儿，重封装时必须原样保留）
import Foundation

enum Mp4Error: LocalizedError {
    case notMp4
    case moovNotFound
    case noAudioTrack
    case missingSampleTable
    case rangeUnsupported
    case badRange

    var errorDescription: String? {
        switch self {
        case .notMp4: return "这不是一个能解析的 mp4（缺 ftyp）"
        case .moovNotFound: return "mp4 里没找到 moov（可能文件没下全）"
        case .noAudioTrack: return "这个 mp4 没有音频轨"
        case .missingSampleTable: return "mp4 的采样表不完整（stts/stsc/stsz 缺一个）"
        case .rangeUnsupported: return "服务器不支持分段下载"
        case .badRange: return "算出来的字节区间不合法"
        }
    }
}

/// 一层盒子（位置都在同一个缓冲里）
struct Mp4Box {
    let type: String
    let start: Int        // 盒头在缓冲里的起点
    let totalSize: Int    // 整盒长度（含盒头）
    let headerSize: Int   // 盒头长度（8 或 16）

    var bodyStart: Int { start + headerSize }
    var bodySize: Int { totalSize - headerSize }
}

/// 一个音频 sample
struct Mp4Sample {
    let offset: Int64     // 在原文件里的绝对字节偏移
    let size: Int32       // 字节长度
    let delta: Int32      // 这个 sample 的时长（timescale 单位）
    let time: Double      // 起始时间（秒）
    let end: Double       // 结束时间（秒）
}

/// 音频轨：采样表 + 重封装要用的原始 stsd
struct Mp4AudioTrack {
    var timescale: Int = 0
    var duration: Double = 0
    var movieTimescale: Int = 1000
    var descIndex: Int = 1
    var wideChunkOffsets: Bool = false
    var samples: [Mp4Sample] = []
    var totalAudioBytes: Int64 = 0
    /// stsd 整盒（原样保留：里面有 AAC 的 AudioSpecificConfig，动了就解不出声音）
    var stsd: Data = Data()
    /// 整个 moov 盒体（重封装时要在它上面做「只重建采样表、其余原样保留」的手术）
    var moovBody: Data = Data()
    /// 音频 trak 盒在 moovBody 里的位置
    var audioTrakBox: Mp4Box? = nil

    struct ByteRange {
        let offset: Int64
        let length: Int64
        var end: Int64 { offset + length }
        let sampleCount: Int
    }

    /// 这段时间窗里有哪些 sample（按时间挑，不是按文件位置）
    func sampleIndices(from: Double, seconds: Double) -> [Int] {
        let t0 = max(0, from)
        let t1 = t0 + max(0.1, seconds)
        var out: [Int] = []
        out.reserveCapacity(2048)
        for (i, s) in samples.enumerated() {
            if s.end > t0 && s.time < t1 { out.append(i) }
        }
        return out
    }

    /// 这段时间窗对应原文件的哪个字节区间。
    ///
    /// 注意：窗口里的音频 sample 在文件里**不一定连续**（视频 chunk 夹在中间），
    /// 所以右端必须按 max(offset+size) 算，不能拿 min+sum(size) 糊弄。
    func range(from: Double, seconds: Double) -> ByteRange? {
        let idx = sampleIndices(from: from, seconds: seconds)
        guard !idx.isEmpty else { return nil }
        var lo = Int64.max
        var hi: Int64 = 0
        for i in idx {
            let s = samples[i]
            lo = min(lo, s.offset)
            hi = max(hi, s.offset + Int64(s.size))
        }
        return ByteRange(offset: lo, length: hi - lo, sampleCount: idx.count)
    }
}

/// 只取音需要的东西：采样表 + 原始 ftyp
struct Mp4AudioSource {
    var track: Mp4AudioTrack
    var ftyp: Data?
}

enum Mp4Parser {

    // MARK: - 解析 moov

    /// 解析 moov 盒体（不含盒头），找出音频轨
    static func parseMoov(_ moovBody: Data) throws -> Mp4AudioTrack {
        let b = [UInt8](moovBody)
        let kids = readBoxes(b, from: 0, to: b.count)

        var movieTimescale = 1000
        if let mvhd = kids.first(where: { $0.type == "mvhd" }) {
            movieTimescale = readTimescale(b, mvhd)
        }

        for trak in kids where trak.type == "trak" {
            let tk = readBoxes(b, from: trak.bodyStart, to: trak.bodyStart + trak.bodySize)
            guard let mdia = tk.first(where: { $0.type == "mdia" }) else { continue }
            let mk = readBoxes(b, from: mdia.bodyStart, to: mdia.bodyStart + mdia.bodySize)
            guard let hdlr = mk.first(where: { $0.type == "hdlr" }) else { continue }
            // hdlr 盒体：version/flags(4) + pre_defined(4) + handler_type(4)
            let kindStart = hdlr.bodyStart + 8
            guard kindStart + 4 <= b.count else { continue }
            let kind = String(bytes: b[kindStart..<(kindStart + 4)], encoding: .isoLatin1) ?? ""
            guard kind == "soun" else { continue }

            guard let mdhd = mk.first(where: { $0.type == "mdhd" }) else { continue }
            let (timescale, durUnits) = parseMdhd(b, mdhd)
            guard timescale > 0 else { continue }

            guard let minf = mk.first(where: { $0.type == "minf" }) else { continue }
            let fk = readBoxes(b, from: minf.bodyStart, to: minf.bodyStart + minf.bodySize)
            guard let stbl = fk.first(where: { $0.type == "stbl" }) else { continue }
            let sk = readBoxes(b, from: stbl.bodyStart, to: stbl.bodyStart + stbl.bodySize)

            guard let sttsB = sk.first(where: { $0.type == "stts" }),
                  let stscB = sk.first(where: { $0.type == "stsc" }),
                  let stszB = sk.first(where: { $0.type == "stsz" }) else {
                throw Mp4Error.missingSampleTable
            }

            var chunkOffsets: [Int64] = []
            var wide = false
            if let stcoB = sk.first(where: { $0.type == "stco" }) {
                chunkOffsets = parseStco(b, stcoB)
            } else if let co64B = sk.first(where: { $0.type == "co64" }) {
                chunkOffsets = parseCo64(b, co64B)
                wide = true
            }

            var track = try buildTrack(bytes: b,
                                       stts: sttsB, stsc: stscB, stsz: stszB,
                                       chunkOffsets: chunkOffsets, wide: wide,
                                       timescale: timescale, durUnits: durUnits)
            track.movieTimescale = movieTimescale > 0 ? movieTimescale : 1000
            if let stsdB = sk.first(where: { $0.type == "stsd" }),
               stsdB.start + stsdB.totalSize <= moovBody.count {
                track.stsd = moovBody.subdata(in: stsdB.start..<(stsdB.start + stsdB.totalSize))
            }
            if track.stsd.isEmpty { throw Mp4Error.missingSampleTable }
            // 原样留住 moov 和这条音频 trak：重封装时除了采样表，其它盒子都要原封不动搬过去
            track.moovBody = moovBody
            track.audioTrakBox = trak
            return track
        }
        throw Mp4Error.noAudioTrack
    }

    // MARK: - 在缓冲里找 moov

    /// 头部缓冲里找 moov（faststart：moov 在 mdat 前面，一次头部请求就够）
    static func findMoovInHead(_ data: Data) -> Mp4Box? {
        let b = [UInt8](data)
        for box in readBoxes(b, from: 0, to: b.count) where box.type == "moov" {
            return box
        }
        return nil
    }

    /// 尾部缓冲里找 moov（moov 在文件末尾）。
    /// 返回它在缓冲里的盒头位置 + 整盒长度。
    static func findMoovInTail(_ data: Data) -> (headerIndex: Int, totalSize: Int)? {
        let b = [UInt8](data)
        guard b.count >= 16 else { return nil }
        var fallback: (Int, Int)? = nil
        var p = b.count - 4
        while p >= 4 {
            // "moov" = 0x6D 0x6F 0x6F 0x76
            if b[p] == 0x6D && b[p+1] == 0x6F && b[p+2] == 0x6F && b[p+3] == 0x76 {
                let hdr = p - 4
                let size32 = Int(readU32(b, hdr))
                if size32 >= 8 {
                    // moov 正好结束于缓冲末尾 = 它结束于文件末尾，最可信
                    if hdr + size32 == b.count { return (hdr, size32) }
                    if fallback == nil { fallback = (hdr, size32) }
                }
            }
            p -= 1
        }
        return fallback
    }

    /// 从「以 moov 盒头开头」的一段字节里取出盒体
    static func body(ofBox bytes: Data) -> Data? {
        let b = [UInt8](bytes)
        guard b.count >= 8 else { return nil }
        let size32 = Int(readU32(b, 0))
        let header = size32 == 1 ? 16 : 8
        guard bytes.count > header else { return nil }
        return bytes.subdata(in: header..<bytes.count)
    }

    /// ftyp 盒（原样保留，重封装后还得靠它表明这是 mp4）
    static func ftypBox(in data: Data) -> Data? {
        let b = [UInt8](data)
        for box in readBoxes(b, from: 0, to: b.count) where box.type == "ftyp" {
            guard box.start + box.totalSize <= data.count else { return nil }
            return data.subdata(in: box.start..<(box.start + box.totalSize))
        }
        return nil
    }

    // MARK: - 底层读取

    static func readBoxes(_ b: [UInt8], from: Int, to: Int) -> [Mp4Box] {
        var out: [Mp4Box] = []
        var i = from
        while i + 8 <= to {
            let size = Int(readU32(b, i))
            let type = String(bytes: b[(i + 4)..<(i + 8)], encoding: .isoLatin1) ?? ""
            var header = 8
            var total = size
            if size == 1 {
                guard i + 16 <= to else { break }
                total = Int(readU64(b, i + 8))
                header = 16
            } else if size == 0 {
                total = to - i
            }
            guard total >= header, i + total <= to else { break }
            out.append(Mp4Box(type: type, start: i, totalSize: total, headerSize: header))
            i += total
        }
        return out
    }

    static func readU32(_ b: [UInt8], _ at: Int) -> UInt32 {
        (UInt32(b[at]) << 24) | (UInt32(b[at + 1]) << 16) | (UInt32(b[at + 2]) << 8) | UInt32(b[at + 3])
    }

    static func readU64(_ b: [UInt8], _ at: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v = (v << 8) | UInt64(b[at + k]) }
        return v
    }

    /// mdhd：timescale + duration
    static func parseMdhd(_ b: [UInt8], _ box: Mp4Box) -> (Int, Int64) {
        let version = b[box.bodyStart]
        if version == 0 {
            let timescale = Int(readU32(b, box.bodyStart + 12))
            let duration = Int64(readU32(b, box.bodyStart + 16))
            return (timescale, duration)
        }
        let timescale = Int(readU32(b, box.bodyStart + 20))
        let duration = Int64(bitPattern: readU64(b, box.bodyStart + 24))
        return (timescale, duration)
    }

    /// mvhd：电影时间刻度
    static func readTimescale(_ b: [UInt8], _ box: Mp4Box) -> Int {
        let version = b[box.bodyStart]
        if version == 0 { return Int(readU32(b, box.bodyStart + 12)) }
        return Int(readU32(b, box.bodyStart + 20))
    }

    /// stco：每个 chunk 在文件里的字节偏移
    static func parseStco(_ b: [UInt8], _ box: Mp4Box) -> [Int64] {
        let count = Int(readU32(b, box.bodyStart + 4))
        var out: [Int64] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append(Int64(readU32(b, box.bodyStart + 8 + i * 4)))
        }
        return out
    }

    /// co64：同上，但是 64 位偏移
    static func parseCo64(_ b: [UInt8], _ box: Mp4Box) -> [Int64] {
        let count = Int(readU32(b, box.bodyStart + 4))
        var out: [Int64] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append(Int64(bitPattern: readU64(b, box.bodyStart + 8 + i * 8)))
        }
        return out
    }

    /// stts：连续 sample 的个数 + 每个的时间增量
    static func parseStts(_ b: [UInt8], _ box: Mp4Box) -> [(Int, Int)] {
        let count = Int(readU32(b, box.bodyStart + 4))
        var out: [(Int, Int)] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let n = Int(readU32(b, box.bodyStart + 8 + i * 8))
            let delta = Int(readU32(b, box.bodyStart + 12 + i * 8))
            out.append((n, delta))
        }
        return out
    }

    /// stsc：chunk 序号 -> 每个 chunk 几个 sample、用哪个采样描述
    static func parseStsc(_ b: [UInt8], _ box: Mp4Box) -> [(Int, Int, Int)] {
        let count = Int(readU32(b, box.bodyStart + 4))
        var out: [(Int, Int, Int)] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let first = Int(readU32(b, box.bodyStart + 8 + i * 12))
            let perChunk = Int(readU32(b, box.bodyStart + 12 + i * 12))
            let desc = Int(readU32(b, box.bodyStart + 16 + i * 12))
            out.append((first, perChunk, desc))
        }
        return out
    }

    /// stsz：统一大小，或者每个 sample 的大小
    static func parseStsz(_ b: [UInt8], _ box: Mp4Box) -> (Int, [Int32]?) {
        let uniform = Int(readU32(b, box.bodyStart + 4))
        let count = Int(readU32(b, box.bodyStart + 8))
        if uniform > 0 { return (uniform, nil) }
        var sizes: [Int32] = []
        sizes.reserveCapacity(count)
        for i in 0..<count {
            sizes.append(Int32(bitPattern: readU32(b, box.bodyStart + 12 + i * 4)))
        }
        return (0, sizes)
    }

    /// 把 stts/stsc/stsz/stco 拼成 sample 表
    static func buildTrack(bytes b: [UInt8],
                           stts: Mp4Box, stsc: Mp4Box, stsz: Mp4Box,
                           chunkOffsets: [Int64], wide: Bool,
                           timescale: Int, durUnits: Int64) throws -> Mp4AudioTrack {
        let tts = parseStts(b, stts)
        let tsc = parseStsc(b, stsc)
        let (uniform, sizesOpt) = parseStsz(b, stsz)

        var track = Mp4AudioTrack()
        track.timescale = timescale
        track.duration = Double(durUnits) / Double(max(timescale, 1))
        track.wideChunkOffsets = wide

        // stts 展开成每个 sample 的时长增量
        var deltas: [Int32] = []
        deltas.reserveCapacity(4096)
        for (n, delta) in tts {
            for _ in 0..<n { deltas.append(Int32(delta)) }
        }

        // stsc：chunk（从 1 开始）-> 每个 chunk 几个 sample、用哪个描述
        func perChunk(_ chunkIndex0: Int) -> (Int, Int)? {
            for i in 0..<tsc.count {
                let first = tsc[i].0
                let next = i + 1 < tsc.count ? tsc[i + 1].0 : chunkOffsets.count + 1
                if first <= chunkIndex0 + 1 && chunkIndex0 + 1 < next {
                    return (tsc[i].1, tsc[i].2)
                }
            }
            return nil
        }

        var offsets: [Int64] = []
        var lengths: [Int32] = []
        var chunkDesc: [Int] = []
        var si = 0
        for ci in 0..<chunkOffsets.count {
            guard let info = perChunk(ci), info.0 > 0 else { continue }
            chunkDesc.append(info.1)
            var pos = chunkOffsets[ci]
            for _ in 0..<info.0 {
                let size = uniform > 0 ? Int32(uniform) : (sizesOpt?[si] ?? 0)
                guard size > 0 else { break }
                offsets.append(pos)
                lengths.append(size)
                pos += Int64(size)
                si += 1
            }
        }

        let n = min(offsets.count, lengths.count, deltas.count)
        guard n > 0 else { throw Mp4Error.missingSampleTable }

        var samples: [Mp4Sample] = []
        samples.reserveCapacity(n)
        var total: Int64 = 0
        var t: Int64 = 0
        for i in 0..<n {
            let start = Double(t) / Double(timescale)
            let delta = deltas[i]
            t += Int64(delta)
            let end = Double(t) / Double(timescale)
            samples.append(Mp4Sample(offset: offsets[i], size: lengths[i], delta: delta,
                                     time: start, end: end))
            total += Int64(lengths[i])
        }
        track.samples = samples
        track.totalAudioBytes = total
        track.descIndex = chunkDesc.first ?? 1
        return track
    }
}
