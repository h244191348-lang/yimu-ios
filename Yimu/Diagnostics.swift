// 诊断回传：把手机上的现场情况直接推回笔记本（192.168.31.17:17868）。
// 以前每次出问题都要靠截图 + 手打，这一版不用了 —— 出问题我自己就能看到。
import Foundation

enum Diagnostics {
    static let collectorHost = "192.168.31.17"
    static let collectorPort = 17868

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// 回传目标：优先发给正在配对的那台电脑（它多半就在你旁边），
    /// 再把历史地址都发一遍，谁收到算谁的。
    /// 换了网络、IP 变了也不用改代码。
    private static var collectorHosts: [String] {
        var list: [String] = []
        let paired = Pairing.shared.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !paired.isEmpty { list.append(paired) }
        for h in ["192.168.31.17", "192.168.3.4"] where !list.contains(h) { list.append(h) }
        return list
    }

    /// 立刻发一条（不等待结果）
    static func send(_ payload: [String: Any]) {
        var body = payload
        body["app"] = "译幕"
        body["version"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        body["at"] = ISO8601DateFormatter().string(from: Date())
        let clean = sanitize(body)
        guard let data = try? JSONSerialization.data(withJSONObject: clean) else { return }
        for host in collectorHosts {
            guard let url = URL(string: "http://\(host):\(collectorPort)/report") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            session.dataTask(with: request) { _, _, _ in }.resume()
        }
    }

    /// 页面里带过来的值可能有 NaN / Infinity（video.duration 就是），
    /// 那种值 JSON 序列化会直接失败，所以先扫一遍。
    private static func sanitize(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = sanitize(v) }
            return out
        }
        if let array = value as? [Any] {
            return array.map { sanitize($0) }
        }
        if let number = value as? NSNumber {
            let d = number.doubleValue
            if d.isNaN || d.isInfinite { return 0 }
            return number
        }
        return value
    }
}
