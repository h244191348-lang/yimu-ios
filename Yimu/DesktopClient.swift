// 与台式机（译幕 2.2）对话：配对检查 + 语音识别翻译。
// 协议与网页版完全一致：POST /speech/<lang>，请求体是 16 kHz 单声道 Int16 原始 PCM，
// 回应 {source, zh, review, asrMs, ms}。
import Foundation

struct DesktopResult {
    let zh: String
    let source: String
    let review: Bool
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
        return DesktopResult(zh: zh,
                             source: object["source"] as? String ?? "",
                             review: object["review"] as? Bool ?? false)
    }
}
