// 页面内收音的桥 —— 2.8 起新增，2.9 扩展。
//
// 做法和 WatchTranslate 一样：视频本来就在这个页面上播着，
// 用 Web Audio 把「正在播的音频」取出来，一小段一小段交回原生，
// 原生送去台式机识别翻译，再把字幕推回页面。
//
// 2.9 的关键改动：绝不把正在播的那个 video 接进 Web Audio。
// 跨域数据在 WebKit 里会被判成污染，接上去元素就被静音
// （用户实测：本来有声音，点完翻译就没声音了），
// 所以改成另开一个「影子 video」，正片的声音一根汗毛都不动。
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
            let extra = body["cors"] as? [String: Any]
            let mode = body["mode"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receiveTapState(state, why: why, text: text, cors: extra, mode: mode)
            }
        case "probe":
            let cors = body["cors"] as? [String: Any]
            let mode = body["mode"] as? String ?? ""
            let mediaURL = body["mediaURL"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receiveProbe(cors: cors, mode: mode, mediaURL: mediaURL)
            }
        case "reset":
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receiveReset()
            }
        case "fullscreen":
            // 网页那边把「全屏」交给我们自己做：
            // 原生把地址栏、导航栏收起来，字幕条挪到画面底下，
            // 这样点完全屏字幕还在（系统播放器那种全屏会把整个 App 盖住）。
            let on = (body["on"] as? NSNumber)?.boolValue ?? false
            DispatchQueue.main.async { [weak self] in
                self?.owner?.receiveFullscreen(on)
            }
        default:
            break
        }
    }
}
