// 把「稀疏取回的音频 sample」重封装成一个只含音频、AVAssetReader 能直接解的 mp4。
//
// 为什么要有这一层：
//   Range 请求只能拿回一段字节（不是完整 mp4），AVAssetReader 不认这种碎片。
//   但 mp4 的采样表已经告诉我们每一段音频的字节位置和时长，
//   于是可以自己拼一个「只有音轨」的 mp4 出来：ftyp + moov + mdat。
//
// 做法的要点：**除了四张采样表，其它盒子一律原样保留**。
//   · stsd 原样保留（AAC 的 AudioSpecificConfig 在里面，动了就解不出声音）
//   · mvhd / tkhd / edts(elst) / mdhd / hdlr / smhd / dinf / sgpd / sbgp 也原样保留
//     —— 这些盒子里有 next_track_ID、handler name、编辑表等元数据，
//        自己从零合成很容易漏字段，而 CoreMedia（AVFoundation）对缺字段是零容忍的：
//        漏一个 next_track_ID 就会报 -11829「此媒体可能已损坏」，
//        而 ffmpeg 却照样能解（ffmpeg 宽容，CoreMedia 严格）——光用 ffmpeg 验证不算数。
//   · 只有 stts / stsc / stsz / stco（这一段用到的 sample）重新生成
//   · 视频轨整条丢掉（新文件里没有视频字节，留着会让解码器报 Invalid NAL unit size）
//
// 产物结构与 `ffmpeg -i x.mp4 -vn -c:a copy` 导出的音轨 mp4 同构（那份 AVFoundation 必认）。
import Foundation

enum Mp4Remuxer {

    enum Failure: LocalizedError {
        case noSamples
        case sampleOutOfRange
        case missingStsd
        case missingMoov

        var errorDescription: String? {
            switch self {
            case .noSamples: return "这一段里没有音频样本"
            case .sampleOutOfRange: return "取回来的字节里找不到这段音频"
            case .missingStsd: return "mp4 里没有音频采样描述（stsd），没法重封装"
            case .missingMoov: return "mp4 里没找到采样表（moov），没法重封装"
            }
        }
    }

    /// 生成只含音频的 mp4
    ///
    /// - Parameters:
    ///   - ftyp: 原文件的 ftyp 盒（没有就自己合成一个）
    ///   - track: 原始音轨（采样表 + 原样保留的 moov）
    ///   - sampleIndices: 这一段要放进新文件的 sample 下标
    ///   - payload: 取回来的字节；payload[0] 对应原文件的 payloadBase 处
    ///   - payloadBase: payload[0] 在原文件里的字节偏移
    static func build(ftyp: Data?,
                      track: Mp4AudioTrack,
                      sampleIndices: [Int],
                      payload: Data,
                      payloadBase: Int64) throws -> Data {
        guard !track.stsd.isEmpty else { throw Failure.missingStsd }
        guard !sampleIndices.isEmpty else { throw Failure.noSamples }
        guard !track.moovBody.isEmpty, let trakBox = track.audioTrakBox else {
            throw Failure.missingMoov
        }

        let picked = sampleIndices.compactMap { idx -> Mp4Sample? in
            (idx >= 0 && idx < track.samples.count) ? track.samples[idx] : nil
        }
        guard !picked.isEmpty else { throw Failure.noSamples }

        // MARK: - 1. mdat 体：按采样表把每个 sample 的字节抠出来

        var mdat = Data()
        mdat.reserveCapacity(picked.reduce(0) { $0 + Int($1.size) })
        for s in picked {
            let start = s.offset - payloadBase
            let end = start + Int64(s.size)
            guard start >= 0, end <= Int64(payload.count) else { throw Failure.sampleOutOfRange }
            mdat.append(payload.subdata(in: Int(start)..<Int(end)))
        }

        // MARK: - 2. 重新生成四张采样表

        let ts = max(track.timescale, 1)
        let audioDur = picked.reduce(0) { $0 + Int($1.delta) }
        let mvts = track.movieTimescale > 0 ? track.movieTimescale : 1000
        let movieDur = Int((Double(audioDur) * Double(mvts) / Double(ts)).rounded())

        let newStts = packBox("stts", sttsBody(deltas: picked.map { $0.delta }))
        let newStsc = packBox("stsc", stscBody(count: picked.count, descIndex: track.descIndex))
        let newStsz = packBox("stsz", stszBody(sizes: picked.map { Int($0.size) }))
        let newChunk: Data = track.wideChunkOffsets
            ? packBox("co64", chunkOffsetBody64())
            : packBox("stco", chunkOffsetBody32())

        // MARK: - 3. 自底向上重建 moov（除了采样表，其它盒子原样保留）

        let moovBytes = [UInt8](track.moovBody)
        let moovKids = Mp4Parser.readBoxes(moovBytes, from: 0, to: moovBytes.count)

        guard let stblBox = findBox(moovBytes, trakBox, ["mdia", "minf", "stbl"]),
              let minfBox = findBox(moovBytes, trakBox, ["mdia", "minf"]),
              let mdiaBox = findBox(moovBytes, trakBox, ["mdia"]) else {
            throw Failure.missingMoov
        }

        // stbl：换掉四张表，丢掉按 sample 索引引用的同步盒（删了样本会错位）
        var stblOut = Data()
        for k in kids(moovBytes, stblBox) {
            switch k.type {
            case "stts": stblOut.append(newStts)
            case "stsc": stblOut.append(newStsc)
            case "stsz": stblOut.append(newStsz)
            case "stco": if !track.wideChunkOffsets { stblOut.append(newChunk) }
            case "co64": if track.wideChunkOffsets { stblOut.append(newChunk) }
            case "stss", "sdtp", "cslg", "subs", "saiz", "saio", "senc",
                 "pict", "tfra", "tfhd", "trun":
                break
            default:
                stblOut.append(raw(moovBytes, k))
            }
        }

        // minf：smhd / dinf 原样保留，stbl 换成新的
        var minfOut = Data()
        for k in kids(moovBytes, minfBox) {
            if k.type == "stbl" {
                minfOut.append(packBox("stbl", stblOut))
            } else {
                minfOut.append(raw(moovBytes, k))
            }
        }

        // mdia：mdhd 的时长按这一段改，minf 换成新的
        var mdiaOut = Data()
        for k in kids(moovBytes, mdiaBox) {
            switch k.type {
            case "mdhd":
                mdiaOut.append(packBox("mdhd", patchMediaDuration(body(moovBytes, k), audioDur)))
            case "minf":
                mdiaOut.append(packBox("minf", minfOut))
            default:
                mdiaOut.append(raw(moovBytes, k))
            }
        }

        // trak：tkhd 的时长按这一段改，edts 的编辑表跟着改，mdia 换成新的
        var trakOut = Data()
        for k in kids(moovBytes, trakBox) {
            switch k.type {
            case "tkhd":
                trakOut.append(packBox("tkhd", patchTrackDuration(body(moovBytes, k), movieDur)))
            case "edts":
                if let e = rebuildEdts(moovBytes, k, movieDur: movieDur) { trakOut.append(e) }
            case "mdia":
                trakOut.append(packBox("mdia", mdiaOut))
            default:
                trakOut.append(raw(moovBytes, k))
            }
        }

        // moov：只留 mvhd + 音频轨（视频轨整条丢掉），udta 也丢
        var moovOut = Data()
        for k in moovKids {
            switch k.type {
            case "mvhd":
                moovOut.append(packBox("mvhd", patchMediaDuration(body(moovBytes, k), movieDur)))
            case "trak":
                if k.start == trakBox.start { moovOut.append(packBox("trak", trakOut)) }
            case "udta":
                break
            default:
                moovOut.append(raw(moovBytes, k))
            }
        }

        // MARK: - 4. 组装 + 回填 chunk 偏移

        let head = ftyp ?? synthFtyp()
        var moov = [UInt8](packBox("moov", moovOut))
        let mdatStart = head.count + moov.count + 8

        let root = Mp4Box(type: "moov", start: 0, totalSize: moov.count, headerSize: 8)
        if let stco = findBox(moov, root, ["trak", "mdia", "minf", "stbl", "stco"]) {
            writeU32(&moov, stco.bodyStart + 8, UInt32(mdatStart))
        } else if let co64 = findBox(moov, root, ["trak", "mdia", "minf", "stbl", "co64"]) {
            writeU64(&moov, co64.bodyStart + 8, UInt64(mdatStart))
        }

        return head + Data(moov) + packBox("mdat", mdat)
    }

    // MARK: - 盒子遍历

    private static func kids(_ bytes: [UInt8], _ box: Mp4Box) -> [Mp4Box] {
        Mp4Parser.readBoxes(bytes, from: box.bodyStart, to: box.bodyStart + box.bodySize)
    }

    /// 在 box 里按路径找盒子（路径是 box 的下一层开始）
    private static func findBox(_ bytes: [UInt8], _ root: Mp4Box, _ path: [String]) -> Mp4Box? {
        var current = root
        for want in path {
            let list = kids(bytes, current)
            guard let hit = list.first(where: { $0.type == want }) else { return nil }
            current = hit
        }
        return current
    }

    private static func raw(_ bytes: [UInt8], _ box: Mp4Box) -> Data {
        Data(bytes[box.start..<(box.start + box.totalSize)])
    }

    private static func body(_ bytes: [UInt8], _ box: Mp4Box) -> Data {
        Data(bytes[box.bodyStart..<(box.bodyStart + box.bodySize)])
    }

    // MARK: - 时长修正

    /// mvhd / mdhd 的 duration 偏移
    private static func patchMediaDuration(_ body: Data, _ newDur: Int) -> Data {
        var p = [UInt8](body)
        guard p.count >= 20 else { return body }
        if p[0] == 1 {
            if p.count >= 32 { writeU64(&p, 24, UInt64(newDur)) }
        } else {
            writeU32(&p, 16, UInt32(newDur))
        }
        return Data(p)
    }

    /// tkhd 的 duration 偏移（比 mvhd 多一个 track_ID，位置不一样）
    private static func patchTrackDuration(_ body: Data, _ newDur: Int) -> Data {
        var p = [UInt8](body)
        guard p.count >= 24 else { return body }
        if p[0] == 1 {
            if p.count >= 36 { writeU64(&p, 28, UInt64(newDur)) }
        } else {
            writeU32(&p, 20, UInt32(newDur))
        }
        return Data(p)
    }

    /// edts/elst：只有一条编辑记录时才改时长；条目数不是 1 就整个丢掉 edts
    /// （宁可没有编辑表，也不要留一条对不上的）
    private static func rebuildEdts(_ bytes: [UInt8], _ edtsBox: Mp4Box, movieDur: Int) -> Data? {
        guard let elst = kids(bytes, edtsBox).first(where: { $0.type == "elst" }) else { return nil }
        var p = [UInt8](body(bytes, elst))
        guard p.count >= 16 else { return nil }
        if p[0] == 0 {
            guard readU32(p, 4) == 1 else { return nil }
            writeU32(&p, 8, UInt32(movieDur))    // segment_duration（电影时间刻度）
            writeU32(&p, 12, 0)                 // media_time（这一段从 0 开始）
        } else {
            guard readU32(p, 4) == 1 else { return nil }
            writeU64(&p, 8, UInt64(movieDur))
            writeU64(&p, 16, 0)
        }
        return packBox("edts", packBox("elst", Data(p)))
    }

    // MARK: - 盒子拼装

    private static func packBox(_ type: String, _ payload: Data) -> Data {
        var d = Data()
        d.append(u32(UInt32(payload.count + 8)))
        d.append(contentsOf: Array(type.utf8))
        d.append(payload)
        return d
    }

    private static func u32(_ v: UInt32) -> Data {
        var b = v.bigEndian
        return Data(bytes: &b, count: 4)
    }

    private static func u64(_ v: UInt64) -> Data {
        var b = v.bigEndian
        return Data(bytes: &b, count: 8)
    }

    private static func writeU32(_ p: inout [UInt8], _ at: Int, _ v: UInt32) {
        guard at >= 0, at + 4 <= p.count else { return }
        p[at] = UInt8((v >> 24) & 0xFF)
        p[at + 1] = UInt8((v >> 16) & 0xFF)
        p[at + 2] = UInt8((v >> 8) & 0xFF)
        p[at + 3] = UInt8(v & 0xFF)
    }

    private static func writeU64(_ p: inout [UInt8], _ at: Int, _ v: UInt64) {
        guard at >= 0, at + 8 <= p.count else { return }
        for i in 0..<8 {
            p[at + i] = UInt8((v >> UInt64(56 - 8 * i)) & 0xFF)
        }
    }

    private static func readU32(_ p: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= p.count else { return 0 }
        return (UInt32(p[at]) << 24) | (UInt32(p[at + 1]) << 16) | (UInt32(p[at + 2]) << 8) | UInt32(p[at + 3])
    }

    private static func synthFtyp() -> Data {
        packBox("ftyp", Data("isom".utf8) + u32(512) + Data("isomiso2mp41".utf8))
    }

    private static func sttsBody(deltas: [Int32]) -> Data {
        var runs: [(count: Int, delta: Int32)] = []
        for d in deltas {
            if let last = runs.last, last.delta == d {
                runs[runs.count - 1].count = last.count + 1
            } else {
                runs.append((1, d))
            }
        }
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(UInt32(runs.count)))
        for r in runs {
            d.append(u32(UInt32(r.count)))
            d.append(u32(UInt32(bitPattern: r.delta)))
        }
        return d
    }

    private static func stscBody(count: Int, descIndex: Int) -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(1))                    // entry_count
        d.append(u32(1))                    // first_chunk
        d.append(u32(UInt32(count)))        // samples_per_chunk
        d.append(u32(UInt32(descIndex)))    // sample_description_index
        return d
    }

    private static func stszBody(sizes: [Int]) -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        if let first = sizes.first, sizes.allSatisfy({ $0 == first }) {
            d.append(u32(UInt32(first)))    // 统一大小
            d.append(u32(UInt32(sizes.count)))
        } else {
            d.append(u32(0))                // 0 = 下面逐个列
            d.append(u32(UInt32(sizes.count)))
            for s in sizes { d.append(u32(UInt32(s))) }
        }
        return d
    }

    private static func chunkOffsetBody32() -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(1))                    // entry_count
        d.append(u32(0))                    // 偏移（后面回填）
        return d
    }

    private static func chunkOffsetBody64() -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(1))                    // entry_count
        d.append(u64(0))                    // 偏移（后面回填）
        return d
    }
}
