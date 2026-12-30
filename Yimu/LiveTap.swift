// 页面内收音的桥 —— 2.8 新增。
//
// 做法和 WatchTranslate 一样：视频本来就在这个页面上播着，
// 用 Web Audio 把「正在播的音频」取出来，一小段一小段交回原生，
// 原生送去台式机识别翻译，再把字幕推回页面。
//
// 好处是不用下载视频文件：防盗链、403、blob/HLS 这些坑全都绕开了。
import Foundation
import WebKit

final class TapBridge: NSObject, WKScriptMessageHandler {
    weak var owner: BrowserViewController?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["t"] as? String else { return }
        switch type {
        case "pcm":
            guard let b64 = body["b64"] as? String,
                  let data = Data(base64Encoded: b64),
                  !data.isEmpty else { return }
            let time = (body["time"] as? NSNumber)?.doubleValue ?? 0
            // 消息本来就在主线程送来，这里还是走主队列，
            // 一来符合主线程隔离，二来多条消息的先后顺序不会乱。
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receivePCM(data, at: time)
            }
        case "tap":
            let state = body["state"] as? String ?? ""
            let why = body["why"] as? String ?? ""
            let text = body["text"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receiveTapState(state, why: why, text: text)
            }
        case "reset":
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receiveReset()
            }
        default:
            break
        }
    }
}
