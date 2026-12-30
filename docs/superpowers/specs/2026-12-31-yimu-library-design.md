# 译幕 · 片库功能设计（2.11）

日期：2026-12-31
状态：已获用户批准，开始实现

## 目的

用户要求：下载下来的视频，能自己决定**保存**还是**删除**；如果字幕已经译好了，
就保存一份**视频带字幕**的成品。

## 现状

- 2.9/2.10 的下载走原生 `URLSession`，文件落在 `FileManager.default.temporaryDirectory`，
  翻译结束就删（`BrowserViewController.runDownload` 末尾的 `removeItem`）。
- 字幕 `cues` 只在内存里（`BrowserViewController.cues`），App 一关就没了。
- App 只有一个界面：`BrowserViewController`（地址栏 + WKWebView + 原生字幕条）。
- 字幕时间已经是「文件时间 = 画面时间」（2.10 改的），这条要保持。

## 方案

新增「片库」：App 内持久化保存「视频文件 + 已译字幕」，用户自己管。

### 存放位置

```
Documents/译幕/视频/<id>.mp4     原片
Documents/译幕/记录/<id>.json    字幕与元数据
Documents/译幕/成品/<标题>-译幕.mp4   烧录字幕后的成品
Documents/译幕/成品/<标题>.srt        外挂字幕文件
```

- `Info.plist` 开 `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`，
  这样「文件」App 里能直接看到「译幕」文件夹。
- 2.9/2.10 遗留在临时目录的 `yimu-full-*` / `yimu-stream-*` 文件，App 启动时清一次。

### 界面

右上角加第三个按钮 📁「片库」→ `LibraryViewController`（表格）：

| 标题 | 副标题 | 操作 |
|---|---|---|
| 视频标题 | 44.8 MB · 14分13秒 · 字幕 78 句（已译到 8:20） | 点开：导出带字幕成品 / 存到文件 / 删除；左滑也能删 |

顶部显示总占用 + 「全部清空」。

### 三个动作

1. **导出带字幕成品**：把中文**烧录**进画面底部（黑底白字），生成新 MP4，
   连同一个 `.srt` 一起丢给系统分享面板（`UIActivityViewController`），
   用户可「存储到文件」或「存储到照片」。
   - 烧录而不是外挂字幕轨：外挂轨很多播放器不认，烧完谁都能看。
   - 字幕没译完也能导，导出的成品只有已译那部分，列表里会写明进度。
2. **存到文件**：把原片（无字幕）丢给分享面板。
3. **删除**：删掉原片、记录、该条目的成品。

### 行为上的取舍（已告知用户）

- 下载的文件**不再用完就删**，默认留在片库，删不删由用户决定。
- 字幕跟着文件一起存盘，退出 App 再进来仍能导出成品。
- 同一个视频（直链 path 相同、token 不同）再次翻译时复用已有文件，不再下一遍。

### 烧录怎么做

`AVMutableComposition`（视频轨+音频轨）→ `AVMutableVideoComposition`
（`renderSize` 取变换后的自然尺寸）→ `AVVideoCompositionCoreAnimationTool`：
每条字幕画成一个 `UIGraphicsImageRenderer` 渲出的 UIImage（黑底白字），
贴到父图层底部；靠一条 `CABasicAnimation`（opacity 1→1，`beginTime = cue.start`，
`duration = cue.end - cue.start`，`isRemovedOnCompletion = true`）控制显隐窗口。

导出用 `AVAssetExportSession(preset: AVAssetExportPresetHighestQuality)`，
iOS 18+ 走 `export(to:as:)`，iOS 16/17 走 `exportAsynchronously` 续体封装。

## 不做什么

- 不做云端保存、不做多视频混剪、不做字幕编辑器（手改文字）。
- 不自动上传成品到任何服务器，成品只落在本机 + 用户自己选的去处。
