// 与台式机（译幕 2.2）对话：配对检查 + 语音识别翻译。
// 协议与网页版完全一致：POST /speech/<lang>，请求体是 16 kHz 单声道 Int16 原始 PCM，
// 回应 {source, zh, review, asrMs, ms}。
import Foundation

/// 一句识别结果：whisper 给的「块内相对时间」（秒）+ 这一句的原文和译文。
///
/// 2.21 新增：桌面端以前把 whisper 的时间戳扔了（-nt），
/// 一整块话并成一条字幕，于是「你准备好了吗？你等这一天很久了。非常久。」
/// 整段在第一句的位置上一次性显示 —— 字幕跟声音对不上，根子在这儿。
struct SpeechLine {
    let start: Double
    let end: Double
    let src: String
    let zh: String
}

struct DesktopResult {
    let zh: String
    let source: String
    let review: Bool
    /// 逐句结果。老桌面端不返回这一项，就是空数组，走整块一条的老路。
    let lines: [SpeechLine]
}

enum DesktopError: LocalizedError {
    case notPaired
    case http(Int, String)
    case badReply

    var errorDescription: String? {
        switch self {
        case .notPaired:
            return "还没有连接台式机，点右上角齿轮填地址和密钥"
        case .http(let code, let text):
            return "台式机返回 \(code)：\(text)"
        case .badReply:
            return "台式机返回的内容看不懂"
        }
    }
}

/// 识别请求的闸门：台式机一次只能识别一段
///
/// 台式机里语音引擎和翻译模型共用一把锁，同时只处理一个请求，
/// 多发过去的会被回一句 429「上一段仍在识别」。
/// 手机这边原来是一段 3 块 × 2 段 = 6 个请求一起打过去，
/// 结果 5 个当场被拒（29 段只出 6 句字幕）。
/// 所以在手机这边也排成队：一次只送一个，认完再送下一个。
actor SpeechGate {
    static let shared = SpeechGate()

    /// 同时跑几路。台式机那边识别是并行进程（whisper-cli 各跑各的），
    /// 翻译才是串行（llama-server 只有一个 slot）。
    /// 一路太慢：174 块全排成一队，模型加载的固定开销把整片拖成好几分钟。
    private let limit = 3
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// 排队等一个位置
    func wait() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
        }
    }

    /// 干完了，把位置交给下一个。
    ///
    /// 注意这里**必须 resume**：只把 continuation 从数组里取出来丢掉的话，
    /// 排在后面的人永远醒不过来 —— 2.18 真机上就是这个坑：
    /// 第一个识别请求成功后整条段循环就卡死，字幕一直停在 0 句。
    func done() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            // 位置直接交给下一个，active 不变（还是那么多路在跑）
            waiters.removeFirst().resume()
        }
    }
}

final class DesktopClient {
    static let shared = DesktopClient()

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    func endpoint(_ path: String) throws -> URL {
        let host = Pairing.shared.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let url = URL(string: "http://\(host):17865\(path)") else {
            throw DesktopError.notPaired
        }
        return url
    }

    /// 配对检查：密钥对不对。
    func check() async throws -> Bool {
        var request = URLRequest(url: try endpoint("/v1/models"))
        request.setValue("Bearer \(Pairing.shared.token)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// 送一段音频给台式机，返回中文译文（排队 + 遇 429 退避重试）。
    ///
    /// 排队是必须的：台式机一次只认一段，并发发过去会被回 429。
    /// 退避重试是兜底：万一台式机忙不过来，也不该把这一段直接丢掉。
    func speechQueued(pcm: Data, lang: String) async throws -> DesktopResult {
        await SpeechGate.shared.wait()
        do {
            let r = try await speechWithRetry(pcm: pcm, lang: lang)
            await SpeechGate.shared.done()
            return r
        } catch {
            await SpeechGate.shared.done()
            throw error
        }
    }

    /// 遇到 429（台式机正忙）就退避后重试，最多 4 次
    private func speechWithRetry(pcm: Data, lang: String, attempts: Int = 4) async throws -> DesktopResult {
        var lastError: Error = DesktopError.badReply
        for attempt in 0..<attempts {
            do {
                return try await speech(pcm: pcm, lang: lang)
            } catch let e as DesktopError {
                if case .http(let code, _) = e, code == 429 {
                    lastError = e
                    let wait = 0.8 * pow(2.0, Double(attempt))
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    continue
                }
                throw e
            }
        }
        throw lastError
    }

    /// 送一段音频给台式机，返回中文译文。
    func speech(pcm: Data, lang: String) async throws -> DesktopResult {
        guard !Pairing.shared.token.isEmpty else { throw DesktopError.notPaired }
        var request = URLRequest(url: try endpoint("/speech/\(lang)"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(Pairing.shared.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = pcm
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DesktopError.badReply }
        if http.statusCode != 200 {
            throw DesktopError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let zh = object["zh"] as? String else {
            throw DesktopError.badReply
        }
        // 2.21：逐句结果（块内相对时间）—— 有就用它按句画字幕
        var lines: [SpeechLine] = []
        if let arr = object["lines"] as? [Any] {
            for item in arr {
                guard let d = item as? [String: Any] else { continue }
                let lineZh = d["zh"] as? String ?? ""
                if lineZh.isEmpty { continue }
                let s = (d["s"] as? NSNumber)?.doubleValue ?? 0
                let e = (d["e"] as? NSNumber)?.doubleValue ?? 0
                lines.append(SpeechLine(start: s,
                                        end: max(e, s),
                                        src: d["src"] as? String ?? "",
                                        zh: lineZh))
            }
        }
        return DesktopResult(zh: zh,
                             source: object["source"] as? String ?? "",
                             review: object["review"] as? Bool ?? false,
                             lines: lines)
    }
}
