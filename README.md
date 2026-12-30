# 译幕 iOS App（WatchTranslate 形态）

打开一个视频网址 → **原网页照常播放**，画面上直接叠加**中文 + 原文双语字幕**。识别与翻译仍然全部在台式机上跑，App 只负责浏览器、取音轨、显示字幕。

这与 WatchTranslate 的工作方式是同一套：浏览器负责放画面，取音轨送去识别，译文再注入回页面显示。

---

## 一、怎么编译（**不需要 Mac**）

iOS 的 `.ipa` 只能在 macOS 上编译出来，但**编译用的机器不必是你的** —— 有三条路，
详细步骤见同目录的 `编译路线-Windows.txt`。

| 路线 | 耗时 | 花费 | 适合 |
|---|---|---|---|
| **GitHub Actions 云编译**（推荐） | 首次 10 分钟配置，之后每次 3-8 分钟 | 0 元 | 想要最少的折腾 |
| **xtool 本地编译** | 首次 40-60 分钟装环境 | 0 元 | 想完全离线、源码不过第三方 |
| **租云 Mac** | 开机 2 分钟 + 编译 10 分钟 | 约 $1/小时 | 想要图形界面 |

### 最快的那条：GitHub Actions 云编译

仓库里已经放好了现成的东西：

- `.github/workflows/build-unsigned-ipa.yml` —— 云机器上跑真正的 Xcode，产出**未签名** ipa
- `toolbox\push-to-github.cmd` —— Windows 上双击，自动提交并推送
- `toolbox\push-to-github.ps1` —— 上面那个的本体

三步：

```powershell
# 1. 双击 app-src\toolbox\push-to-github.cmd，按提示填 GitHub 仓库地址
# 2. 打开仓库的 Actions 页，等「构建未签名 ipa」跑完，
#    在 Artifacts 里下载 Yimu-unsigned-ipa-*（解包出来就是 ipa）
# 3. 用你现有的侧载工具（iPASide / Sideloadly）用自己的免费 Apple ID 签名，装进 iPhone
```

未签名包的内部结构是 `Payload/Yimu.app`，这正是侧载工具要的东西。
**签名 7 天过期，一周重签一次** —— 和你现在给 XToys 续签是同一套流程。

> 公开仓库的 macOS runner 免费；私有仓库也够用（免费额度折算约 200 分钟/月）。

#### 为什么流水线里排了四条

2026-11 起 GitHub 的 macOS runner 严重缺货，一个池子可能排队十几分钟。
流水线同时排 `macos-15` / `macos-15-intel` / `macos-26` / `macos-26-intel` 四条，
这四个标签分属不同机器池，谁先腾出空位谁先跑，谁先跑完谁先出 ipa。
（`macos-14` 已于 2026-11-02 退役，不能用。）

#### 一个坑：Info.plist 千万别交给 XcodeGen

如果 `project.yml` 里写了

```yaml
info:
  path: Yimu/Info.plist
```

XcodeGen 会用它自己的默认模板**整个覆盖**这个文件 ——
结果 `NSAppTransportSecurity`（局域网 HTTP 放行）、`NSLocalNetworkUsageDescription`
（iOS 14+ 访问局域网的用途说明）、`CFBundleDisplayName`、屏幕方向全丢，
装到手机上连台式机都连不上。

本项目改用 `INFOPLIST_FILE: Yimu/Info.plist` 直接指向自己的文件，XcodeGen 不再插手；
流水线里还加了硬校验：成品 ipa 的 `Info.plist` 缺关键键就直接判失败，不会再悄悄出一个装上不能用的包。

### 有 Mac 的老办法（依然有效）

```bash
brew install xcodegen
xcodegen generate
open Yimu.xcodeproj     # Signing 里把 Team 改成你自己的（免费 Apple ID 即可）
```

免费账号签出来的包同样 **7 天过期**，过期重编译重签重装。


---

## 二、编译完怎么用

1. 台式机上跑 **译幕 2.2**（`LocalSub-2.2.exe`），点「开启手机连接」。
2. App 里点右上角齿轮，填：
   - **台式机地址**（默认 `192.168.31.106`）
   - **访问密钥**：台式机网页最下面「原有文字试译与 API 设置」里复制，形如 `ls-…`
   - 点「测试连接」，变绿就是通了
3. 地址栏输入视频页网址 → 打开 → **播放正片** → 点右上角**「译幕」**。
4. 画面上开始出现双语字幕，往前预读约 30 秒。

---

## 三、各个文件干什么

| 文件 | 作用 |
|---|---|
| `AppDelegate.swift` | 入口，只把浏览器控制器放进导航栏 |
| `BrowserViewController.swift` | 内置浏览器（WKWebView）+ 地址栏 + 注入字幕 + 预读循环 + 设置 |
| `yimu-overlay.js` | 注入脚本：在原页面的 `<video>` 上叠加字幕层，并给 video 挂一条 WebVTT 字幕轨 |
| `AudioExtractor.swift` | AVAssetReader 从视频直链读音轨，切成 1.2~8 秒的小段（16 kHz 单声道 Int16） |
| `DesktopClient.swift` | 和台式机说话：`POST /speech/<lang>`，请求体是原始 PCM |
| `Pairing.swift` | 台式机地址存偏好设置、密钥存钥匙串 |
| `Info.plist` | 允许局域网 HTTP（连台式机）与普通 HTTP 视频源 |
| `project.yml` | XcodeGen 工程描述，用 `xcodegen generate` 生成 .xcodeproj |
| `编译路线-Windows.txt` | **Windows 上出 ipa 的三条路**，先看这个 |
| `.github/workflows/` | 云编译流水线（GitHub Actions） |
| `toolbox/push-to-github.cmd` | Windows 双击：把源码推上 GitHub 以触发云编译 |

### 字幕为什么会有两条路

- **页面覆盖层**（`#yimu-overlay`）：中文在上、英文在下，压在视频画面底边，深色渐变底 —— 平时显示的就是它。
- **WebVTT 字幕轨**：iOS 万一还是把视频接管进系统播放器（左边 ✕、右边分享键那条），页面上的覆盖层会被系统画面盖住看不见，这时字幕轨改成 `showing`，由系统播放器自己显示同一批字幕，不会白屏。

注入脚本里给 `<video>` 加了 `pointer-events:none`，目的就是**让手指碰不到视频**，从根上不让 iOS 接管。

### 音频为什么绕一圈直链

页面里的 `<video>` 是跨域的，`createMediaElementSource` 读出来会是静音。所以 App 用原生的 `AVAssetReader` 直接读**视频直链**（注入脚本从页面拿到的 `video.currentSrc`），不受 CORS 限制。原生侧还顺带支持 HLS —— 这是网页版（只支持普通 MP4）做不到的。

---

## 四、已知限制（写代码时就在，编译前请知悉）

- **这一版已经在真机上跑起来了**（2026-12-31 装到 iPhone，bundle `com.localsub.yimu.PF5H36R8WB`），
  但字幕的实际效果、局域网权限弹窗、以及不同站点的取音轨成功率，仍需要你实机逐个确认。
  2.5 起报错改成能指路的句子（以前直接抛系统的「操作已停止」这类原文），
  并且会把网页里已有的 Cookie 带给音轨请求 —— 有些站的音轨要登录态才给。
- **视频直链要能独立读取音轨**：需要登录态、加密或防盗链的站点，App 取不到音轨 → 就没法翻译（页面照常能播，但没有字幕）。
- **识别语言**：目前固定英语（`/speech/en`），界面里还没做语言切换；台式机那侧支持 en/ja/ko/de/fr/es/ru/auto。
- **字幕显示在原视频上**，视频在页面里缩放或滚动时字幕跟着走（注入脚本用 `requestAnimationFrame` 跟随）。
- 音轨预读按 12 秒一块，读到播放位置前方约 30 秒为止。
- App 内置浏览器是 WKWebView，没有脚本拦截器、无痕模式这类扩展功能 —— WatchTranslate 依赖 Chrome 扩展才能做到的事，这里靠原生能力替代。
