# 译幕 · 片库功能实现计划（2.11）

日期：2026-12-31
设计：`docs/superpowers/specs/2026-12-31-yimu-library-design.md`
执行方式：本会话内直接实现（用户明确要求「现在动手」）

## 全局约束

- 部署目标 iOS 16.0（`project.yml` 的 `deploymentTarget`），Swift 5.0 语言模式。
- Windows 上没有 swiftc，编译只能靠 GitHub Actions 的 macOS runner。
  提交前必须跑 `work/ios22/swift_lint.py` 做括号配平检查（已抓到过一处少 `]` 的错）。
- 字幕时间 = 视频文件时间 = 画面时间，不要改这条。
- 任何远程登录/外部服务都要先征得用户同意；本功能全在手机本地，不碰网络。
- 版本号三处同步：`Info.plist` 的 `CFBundleShortVersionString`、`project.yml` 的
  `MARKETING_VERSION`、`Diagnostics.swift` 里改成读 Bundle（以后不用再手改）。

## 文件结构

| 文件 | 职责 |
|---|---|
| `Yimu/VideoLibrary.swift`（新） | 片库数据：路径、条目、增删改查 |
| `Yimu/SubtitleExporter.swift`（新） | 烧录字幕导出 MP4 + 生成 SRT |
| `Yimu/LibraryViewController.swift`（新） | 片库列表界面 |
| `Yimu/BrowserViewController.swift`（改） | 下载落到片库、字幕写回、右上角入口 |
| `Yimu/Info.plist`（改） | 版本 2.11 + 文件共享开关 |
| `Yimu/Diagnostics.swift`（改） | 版本号读 Bundle |

## 任务

### 任务 1：片库数据层

- [ ] 建 `Yimu/VideoLibrary.swift`：`LibraryPaths`（根/视频/记录/成品 四个目录 + `cleanupTemp()`）、
      `Caption`（从 BrowserViewController 搬过来，加 `Codable`）、`LibraryEntry`、`VideoLibrary`。
- [ ] `VideoLibrary` 接口：
      `load()`、`entry(matchingPath:)`、`register(title:sourceURL:sourcePath:fileName:byteSize:duration:) -> LibraryEntry`、
      `update(_:)`、`remove(_:)`、`removeAll()`、`productFiles(for:)`、`totalBytes()`。
- [ ] 验收：`swift_lint.py` 通过；`Caption` 在 BrowserViewController 里不再重复定义。

### 任务 2：字幕烧录导出

- [ ] 建 `Yimu/SubtitleExporter.swift`：`srtText(_:)`、`export(video:cues:name:progress:) async throws -> Product`。
- [ ] `export` 内部：`AVMutableComposition`（视频+音频）→ `AVMutableVideoComposition`
      （renderSize 取 `naturalSize.applying(preferredTransform)`）→ 每条字幕一个
      `UIGraphicsImageRenderer` 渲出的黑底白字图层贴在底部 →
      `AVVideoCompositionCoreAnimationTool` → `AVAssetExportSession`。
- [ ] 字幕显隐：`layer.beginTime = AVCoreAnimationBeginTimeAtZero + cue.start`，
      `layer.duration = cue.end - cue.start`，模型 `opacity = 0`，
      再加一条 `CABasicAnimation(opacity 0→1)` 控制淡入。
- [ ] 验收：`swift_lint.py` 通过；导出失败要给出中文错误（`ExportError.errorDescription`）。

### 任务 3：片库界面

- [ ] 建 `Yimu/LibraryViewController.swift`：表格列表 + 表头（数量/占用）+ 「全部清空」+「关闭」。
- [ ] 每行副标题：`44.8 MB · 14分13秒 · 字幕 78 句（已译到 8:20）`。
- [ ] 点一行弹出操作表：导出带字幕成品 / 存到文件（原片）/ 删除 / 取消；左滑也能删。
- [ ] 导出时显示进度遮罩，完成后用 `UIActivityViewController` 分享 [mp4, srt]。
- [ ] 验收：没有字幕的条目点「导出」要提示「还没有字幕」而不是崩。

### 任务 4：接到翻译流程上

- [ ] `BrowserViewController`：
      - 删掉本文件里的 `struct Caption`（改用 VideoLibrary 那份）。
      - 下载目标从临时目录改成 `LibraryPaths.video`，整份下完登记进片库。
      - 同一 path 的视频复用已有文件，不重复下载。
      - 每译出一批字幕就写回片库（`cues` + `subtitleEnd`）。
      - 翻译结束**不再删文件**，删不删由用户在片库里决定。
      - 右上角加 📁 按钮 → `LibraryViewController`。
      - 启动时 `LibraryPaths.cleanupTemp()` 清掉 2.9/2.10 遗留的临时文件。
- [ ] 验收：`swift_lint.py` 通过；状态栏提示「点右上角文件夹可导出带字幕的成品」。

### 任务 5：版本与配置

- [ ] `Info.plist`：`CFBundleShortVersionString` → 2.11，加 `UIFileSharingEnabled`、
      `LSSupportsOpeningDocumentsInPlace`。
- [ ] `project.yml`：`MARKETING_VERSION` → "2.11"。
- [ ] `Diagnostics.swift`：版本读 `Bundle.main.infoDictionary?["CFBundleShortVersionString"]`。
- [ ] 验收：CI 编出 ipa，`Info.plist` 里版本是 2.11。

### 任务 6：云编译 + 装机 + 实测

- [ ] 推送 → 盯 CI → 拿到未签名 ipa → 签名 → 覆盖安装。
- [ ] 实机：翻一次「译幕」→ 下载完进片库 → 导出带字幕成品 → 成品里字幕跟画面对得上。
- [ ] 实机：删除一条 → 文件真的没了。

## Review Focus（容易咬人的地方）

1. 页面 `video.duration` 可能是 NaN → 写进 JSON 会整条序列化失败（片库条目直接丢）。
2. 标题里有 `/` 等字符 → 当文件名会把目录建歪，导出成品直接失败。
3. 同一直链的 token 每次都变 → 用完整 URL 去重会失效，要比 path。
4. 字幕没译完就导出 → 成品只有半截，列表必须写明进度，别让人以为导出失败了。
5. 导出 14 分钟片子要一两分钟 → 必须有进度和「别重复点」的遮挡，不然会连点好几个导出。
