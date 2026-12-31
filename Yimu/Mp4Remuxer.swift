// 把「稀疏取回的音频 sample」重封装成一个只含音频、AVAssetReader 能直接解的 mp4。
//
// 为什么要有这一层：
//   Range 请求只能拿回一段字节（不是完整 mp4），AVAssetReader 不认这种碎片。
//   但 mp4 的采样表已经告诉我们每一段音频的字节位置和时长，
//   于是可以自己拼一个「只有音轨」的 mp4 出来：ftyp + moov + mdat。
//
// 做法（跟 Python 参考实现 mp4_remux_v5.py 一致，验证过）：
//   · stsd **原样抄**（AAC 的 AudioSpecificConfig 在里面，动了就解不出声音）
//   · stts / stsc / stsz / stco 按这一段的 sample 重新生成
//   · mvhd / tkhd / mdhd / hdlr / smhd / dinf 重新合成
//   · 视频轨整条丢掉（新文件里没有视频字节，留着会让解码器报 Invalid NAL unit size）
//
// 验证：测试片 0-30 秒窗口 -> 重封装 -> ffmpeg 零错误解码，
//       解出来的 PCM 与原片逐字节一致。
import Foundation

enum Mp4Remuxer {

    enum Failure: LocalizedError {
        case noSamples
        case sampleOutOfRange
        case missingStsd

        var errorDescription: String? {
            switch self {
            case .noSamples: return "这一段里没有音频样本"
            case .sampleOutOfRange: return "取回来的字节里找不到这段音频"
            case .missingStsd: return "mp4 里没有音频采样描述（stsd），没法重封装"
            }
        }
    }

    /// 生成只含音频的 mp4
    ///
    /// - Parameters:
    ///   - ftyp: 原文件的 ftyp 盒（没有就自己合成一个）
    ///   - track: 原始音轨（采样表 + stsd）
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

        let picked = sampleIndices.compactMap { idx -> Mp4Sample? in
            (idx >= 0 && idx < track.samples.count) ? track.samples[idx] : nil
        }
        guard !picked.isEmpty else { throw Failure.noSamples }

        // 1. 把这些 sample 的字节从 payload 里抠出来，拼成新的 mdat 体
        var mdat = Data()
        mdat.reserveCapacity(picked.reduce(0) { $0 + Int($1.size) })
        for s in picked {
            let start = s.offset - payloadBase
            let end = start + Int64(s.size)
            guard start >= 0, end <= Int64(payload.count) else { throw Failure.sampleOutOfRange }
            mdat.append(payload.subdata(in: Int(start)..<Int(end)))
        }

        // 2. 重新生成采样表
        let ts = max(track.timescale, 1)
        let audioDur = picked.reduce(0) { $0 + Int($1.delta) }
        let mvts = track.movieTimescale > 0 ? track.movieTimescale : 1000
        let movieDur = Int((Double(audioDur) * Double(mvts) / Double(ts)).rounded())

        let stts = box("stts", sttsBody(deltas: picked.map { $0.delta }))
        let stsc = box("stsc", stscBody(count: picked.count, descIndex: track.descIndex))
        let stsz = box("stsz", stszBody(sizes: picked.map { Int($0.size) }))
        let chunkBox: Data = track.wideChunkOffsets
            ? box("co64", chunkOffsetBody64())
            : box("stco", chunkOffsetBody32())

        let stbl = box("stbl", track.stsd + stts + stsc + stsz + chunkBox)
        let minf = box("minf", box("smhd", smhdBody()) + dinfBox() + stbl)
        let mdia = box("mdia", box("mdhd", mdhdBody(timescale: ts, duration: audioDur))
                       + box("hdlr", hdlrBody()) + minf)
        let trak = box("trak", box("tkhd", tkhdBody(trackID: 1, duration: movieDur)) + mdia)
        var moov = box("moov", box("mvhd", mvhdBody(timescale: mvts, duration: movieDur)) + trak)

        // 3. 回填 stco：mdat 的数据起点 = ftyp + moov + mdat 盒头
        let head = ftyp ?? synthFtyp()
        let mdatStart = head.count + moov.count + 8
        // stco 是 moov 里的最后一个盒，它的偏移值在盒头(8) + version/flags(4) + count(4) 之后
        let valueAt = moov.count - chunkBox.count + 16
        if track.wideChunkOffsets {
            moov.replaceSubrange(valueAt..<(valueAt + 8), with: u64(UInt64(mdatStart)))
        } else {
            moov.replaceSubrange(valueAt..<(valueAt + 4), with: u32(UInt32(mdatStart)))
        }

        return head + moov + box("mdat", mdat)
    }

    // MARK: - 盒子拼装

    private static func u32(_ v: UInt32) -> Data {
        var b = v.bigEndian
        return Data(bytes: &b, count: 4)
    }

    private static func u16(_ v: UInt16) -> Data {
        var b = v.bigEndian
        return Data(bytes: &b, count: 2)
    }

    private static func u64(_ v: UInt64) -> Data {
        var b = v.bigEndian
        return Data(bytes: &b, count: 8)
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        var d = Data()
        d.append(u32(UInt32(payload.count + 8)))
        d.append(contentsOf: Array(type.utf8))
        d.append(payload)
        return d
    }

    /// 单位矩阵
    private static func unityMatrix() -> Data {
        var d = Data()
        for v: UInt32 in [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000] {
            d.append(u32(v))
        }
        return d
    }

    private static func synthFtyp() -> Data {
        box("ftyp", Data("isom".utf8) + u32(512) + Data("isomiso2mp41".utf8))
    }

    private static func mvhdBody(timescale: Int, duration: Int) -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(0))                    // creation
        d.append(u32(0))                    // modification
        d.append(u32(UInt32(timescale)))
        d.append(u32(UInt32(duration)))
        d.append(u32(0x00010000))           // rate 1.0
        d.append(u16(0x0100))               // volume 1.0
        d.append(u16(0))                    // reserved
        d.append(Data(count: 8))            // reserved x2
        d.append(unityMatrix())
        d.append(Data(count: 24))           // pre_defined
        return d
    }

    private static func tkhdBody(trackID: Int, duration: Int) -> Data {
        var d = Data()
        d.append(u32(0x00000007))           // version 0, flags = enabled|in movie|in preview
        d.append(u32(0))                    // creation
        d.append(u32(0))                    // modification
        d.append(u32(UInt32(trackID)))
        d.append(u32(0))                    // reserved
        d.append(u32(UInt32(duration)))
        d.append(Data(count: 8))            // reserved x2
        d.append(u16(0))                    // layer
        d.append(u16(0))                    // alternate_group
        d.append(u16(0x0100))               // volume
        d.append(u16(0))                    // reserved
        d.append(unityMatrix())
        d.append(u32(0))                    // width
        d.append(u32(0))                    // height
        return d
    }

    private static func mdhdBody(timescale: Int, duration: Int) -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(0))                    // creation
        d.append(u32(0))                    // modification
        d.append(u32(UInt32(timescale)))
        d.append(u32(UInt32(duration)))
        d.append(u16(0x55C4))               // language 'und'
        d.append(u16(0))                    // pre_defined
        return d
    }

    private static func hdlrBody() -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u32(0))                    // pre_defined
        d.append(contentsOf: Array("soun".utf8))
        d.append(Data(count: 12))           // reserved
        d.append(Data([0]))                 // name（空）
        return d
    }

    private static func smhdBody() -> Data {
        var d = Data()
        d.append(u32(0))                    // version 0 + flags
        d.append(u16(0))                    // balance
        d.append(u16(0))                    // reserved
        return d
    }

    private static func dinfBox() -> Data {
        let urlBox = box("url ", u32(1))     // flags = 1（数据在这个文件里）
        let dref = box("dref", u32(0) + u32(1) + urlBox)
        return box("dinf", dref)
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
