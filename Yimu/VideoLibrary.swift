// 片库：手机本地存着「下载下来的视频 + 已译出的字幕」。
//
// 2.9/2.10 是「用完就删」，用户要求改成自己决定保存还是删除，
// 所以文件落到 Documents/译幕/ 下面，退出 App 也在；
// 开了文件共享之后，「文件」App 里能直接看到「译幕」这个文件夹。
import Foundation

/// 存放路径。单独放一个 enum，不要 @MainActor —— LibraryEntry 的计算属性要用它。
enum LibraryPaths {
    static var root: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("译幕", isDirectory: true)
    }
    static var video: URL { root.appendingPathComponent("视频", isDirectory: true) }
    static var record: URL { root.appendingPathComponent("记录", isDirectory: true) }
    static var product: URL { root.appendingPathComponent("成品", isDirectory: true) }

    static func ensure() {
        for d in [root, video, record, product] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    /// 2.9/2.10 遗留在临时目录里的下载文件，顺手清掉，别白占手机空间
    static func cleanupTemp() {
        let dir = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files {
            let n = f.lastPathComponent
            if n.hasPrefix("yimu-full-") || n.hasPrefix("yimu-stream-") || n.hasPrefix("yimu-media-")
                || n.hasPrefix("yimu-seg-") || n.hasPrefix("yimu-probe") {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    /// 标题拿来当文件名之前先消毒：斜杠会把目录建歪
    static func safeFileName(_ title: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = title.components(separatedBy: bad).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "视频" : String(trimmed.prefix(40))
    }
}

/// 一条字幕。时间 = 视频文件里的时间 = 画面时间（2.10 起严格对齐）
struct Caption: Codable {
    let start: Double
    let end: Double
    let zh: String
    let src: String
}

/// 按 path 生成一个固定的 id。
///
/// 2.17 走「只取音」这条路时，片库记录要先建起来（段缓存挂在 id 上），
/// 但整份视频是后台下的、可能中断重来 —— id 必须稳定，
/// 否则每跑一轮换一个 id，段缓存就接不上了（等于每次从头译一遍）。
enum LibraryStableId {
    static func forPath(_ path: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in path.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return "p" + String(h, radix: 16)
    }
}

/// 片库里的一条：一个视频文件 + 它已译出的字幕
struct LibraryEntry: Codable {
    let id: String
    var title: String
    var sourcePath: String        // 直链的 path（去掉 token），用来认出「同一个视频」
    var sourceURL: String
    var fileName: String
    var byteSize: Int64
    var duration: Double
    var createdAt: Date
    var subtitleEnd: Double       // 已译到第几秒
    var cues: [Caption]

    var videoURL: URL { LibraryPaths.video.appendingPathComponent(fileName) }
    var recordURL: URL { LibraryPaths.record.appendingPathComponent(id + ".json") }
    var productName: String { LibraryPaths.safeFileName(title) }
}

@MainActor
final class VideoLibrary {
    static let shared = VideoLibrary()

    private(set) var entries: [LibraryEntry] = []

    private init() {
        LibraryPaths.ensure()
        load()
    }

    func load() {
        LibraryPaths.ensure()
        var list: [LibraryEntry] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: LibraryPaths.record,
                                                                 includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f),
                  let e = try? JSONDecoder().decode(LibraryEntry.self, from: data) else { continue }
            if FileManager.default.fileExists(atPath: e.videoURL.path) {
                // 2.27：老记录里存的是「一个时间段一条」（可能含好几句话），
                // 读进来就按句切开 —— 导出成品 / SRT / 自带播放器都吃这份。
                var fixed = e
                fixed.cues = CaptionSplitter.split(e.cues)
                list.append(fixed)
            } else {
                try? FileManager.default.removeItem(at: f)   // 视频没了，记录也一并扔掉
            }
        }
        list.sort { $0.createdAt > $1.createdAt }
        entries = list
    }

    /// 同一个视频（直链 path 相同）已经**完整**下过并且文件还在，就复用，别再下一遍
    ///
    /// byteSize > 0 = 这份视频确实下完了。
    /// 2.17 的「只取音」是边译边在后台下原片的，下到一半的记录 byteSize 还是 0 ——
    /// 那种文件不能拿来解码（moov 还在文件末尾，根本没下到），
    /// 要是当完整文件用，每一段都会解不出声音、被记成空段，字幕就永远不出来了。
    func entry(matchingPath path: String) -> LibraryEntry? {
        entries.first {
            $0.sourcePath == path && $0.byteSize > 0
                && FileManager.default.fileExists(atPath: $0.videoURL.path)
        }
    }

    @discardableResult
    func register(title: String, sourceURL: String, sourcePath: String,
                  fileName: String, byteSize: Int64, duration: Double,
                  id: String? = nil) -> LibraryEntry {
        let entry = LibraryEntry(id: id ?? UUID().uuidString,
                                 title: title.isEmpty ? "未命名视频" : title,
                                 sourcePath: sourcePath,
                                 sourceURL: sourceURL,
                                 fileName: fileName,
                                 byteSize: byteSize,
                                 duration: duration.isFinite ? duration : 0,
                                 createdAt: Date(),
                                 subtitleEnd: 0,
                                 cues: [])
        entries.insert(entry, at: 0)
        save(entry)
        return entry
    }

    func update(_ entry: LibraryEntry) {
        if let i = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[i] = entry
        }
        save(entry)
    }

    func save(_ entry: LibraryEntry) {
        LibraryPaths.ensure()
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: entry.recordURL, options: .atomic)
    }

    /// 删一条：原片 + 记录 + 段缓存 + 这条做出来的成品
    func remove(_ entry: LibraryEntry) {
        try? FileManager.default.removeItem(at: entry.videoURL)
        try? FileManager.default.removeItem(at: entry.recordURL)
        SegmentBook.remove(for: entry.id)
        for f in productFiles(for: entry) {
            try? FileManager.default.removeItem(at: f)
        }
        entries.removeAll { $0.id == entry.id }
    }

    func removeAll() {
        for e in entries { remove(e) }
        entries.removeAll()
    }

    /// 这条视频做出来的成品文件
    func productFiles(for entry: LibraryEntry) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: LibraryPaths.product,
                                                                 includingPropertiesForKeys: nil)) ?? []
        let base = entry.productName
        return files.filter { $0.lastPathComponent.hasPrefix(base) }
    }

    func totalBytes() -> Int64 {
        entries.reduce(0) { $0 + $1.byteSize }
    }
}
