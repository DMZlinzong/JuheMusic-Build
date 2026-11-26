# 状态报告：聚合音乐 iOS 版 v1（工程源码）

日期：2026-11-26
位置：`~/workspace/ios-app/`
工程：`JuheMusic-iOS.xcodeproj`（Xcode 16 模板形态，单 App target）

> **一句话结论：工程源码已完成，iPhone + iPad 通用；但本机是 Linux，
> 没有 Xcode，做不出能安装的 IPA，也没有在任何真机上跑过。
> 出 IPA 需要 Mac + Apple Developer 账号，按 README §在 Mac 上编译出 IPA 走。**

## 这次完成了什么

### 真实实现（不是空壳）

| 模块 | 文件 | 实现程度 |
|---|---|---|
| 搜索/播放/推荐/歌词/下载/设置/队列 UI | `Views/*.swift`、`ViewModels/HomeViewModel.swift` | 完整 SwiftUI 界面，含自适应布局 |
| 播放器 | `Services/PlaybackService.swift` | AVPlayer 封装：播/停/上下曲/进度条、后台音频、锁屏 Now Playing、远程命令、来电打断恢复、播完自动下一曲 |
| 队列恢复 | `Services/QueueStore.swift` + `PlaybackService.restoreFromSnapshotIfNeeded()` | JSON 快照持久化（防抖写 + 后台强制写），启动恢复一次，队列为空不播 |
| LRC 解析 | `Services/LyricsService.swift` | 完整实现：元信息标签、[offset:]、多时间标签、1–3 位小数、二分查找当前行、序列化回 LRC |
| 下载三选一 | `Services/DownloadService.swift` + `Views/DownloadOptionsSheet.swift` | 音频/封面/歌词分开选（默认只勾音频），同名保存，带进度，任务去重，封面/歌词失败不拖垮音频 |
| 解析管线 | `Services/AudioSourceResolver.swift` | 缓存（完整才用）→ 播放解析（Dolby 开/关 × 音质回退）→ 离线回退 → 抛最后异常；与安卓侧结论一致 |
| 音源请求构造 | `Services/MusicSourceAPI.swift` | QQ `song/url`、网易 `ncm/song/url` 的 `level` 参数与请求头按安卓侧复现；上游地址集中在 `SourceConfiguration` |
| 登录态 | `Services/SessionStore.swift` | Keychain 存储会话，下载任务 ownerKey 与安卓侧算法一致 |
| 自适应布局 | `Views/HomeView.swift`、`Views/PlayerView.swift` | iPhone 窄屏 / iPad 宽屏（分屏/横竖屏）两套布局；推荐按钮用 `ViewThatFits`，放不下自动退成横向滚动，永远可点 |
| 工程文件 | `JuheMusic-iOS.xcodeproj/project.pbxproj` | 生成器在 `tools/gen_pbxproj.py`（改文件清单后重跑即可）；`TARGETED_DEVICE_FAMILY = 1,2`（Universal） |
| App 图标 | `Assets.xcassets/AppIcon.appiconset/` | 占位纯色图 13 张（程序生成），正式图标待替换 |

### 占位 / 待联调（代码里已标明）

| 事项 | 位置 | 说明 |
|---|---|---|
| 搜索/推荐/网易歌词端点 | `MusicSourceAPI.swift` 的 `SourceEndpoints` | 路径与参数名未在 smali 中核实，首次联调按 README §音源请求核对清单改一处即可 |
| QQ/网易解析响应 JSON 字段 | `SourceResponseDecoder` | 按几种常见包法容错解码，联调时以实测为准 |
| 登录 UI | `SettingsView.swift` | 登录按钮目前弹“待联调”提示；Keychain 存储已实现，登录接口对上后接 |
| MD5 校验 | `DownloadService.swift` 注释 | 安卓有，iOS v1 没做（CryptoKit 无 MD5），见 README |
| App 图标 | `AppIcon.appiconset` | 占位图，正式图标待替换 |
| 包名 | 工程配置 | 占位 `com.example.juhemusic.ios`，正式包名待用户确认 |

## 本机验证情况（诚实记录）

本机是 Linux，`which swift` / `swiftc` / `xcodebuild` 全部不存在，
**Swift 代码一次都没编译过**。已做的静态检查：

- 全部 21 个 Swift 文件括号平衡（去注释/字符串后统计）通过；
- `project.pbxproj` 大括号/圆括号平衡，68 个对象 UUID 无重复定义，
  21 个 Swift 文件全在 Sources 编译相中，与磁盘文件一一对应；
- 图标 13 张 PNG 校验通过（签名与尺寸）；
- 交叉引用抽查：跨文件调用的类型与方法均已定义（修过一处：
  `DownloadService` 曾直接访问 `resolver.cache` 私有字段，
  已改为经 `AudioSourceResolver.storeDownloadedFile` 转发）；
- 读过安卓侧依据：`juhe-phone/REPORT.md`（v1–v5）、`FINDINGS-phone.md`、
  `FINDINGS.md`、LX 宿主脚本 `assets/lx/host.js`、
  smali 实证（`NeteaseGateway` 的 `ncm/song/url` 分流、
  `QqMusicRepository` 的 `song/url`、`api.bileizhen.top/api/netease` 中继）。

**未验证的**：Xcode 打开工程、Swift 编译、模拟器/真机运行、音源真实请求、
后台播放、下载、续播——全部都要在 Mac + 真机上走一遍。
`PlaybackService` 的 `deinit` 里访问播放器状态在 Swift 5 模式下应无报错，
若 Xcode 报警告，按警告提示调整即可。

## 出 IPA 还缺什么（按顺序）

1. **Mac + Xcode 16**（iPad 不能编译——iPadOS 上没有 Xcode；iPad 是测试设备）。
2. **Apple Developer 账号**：TestFlight/分发要付费会员（$99/年）；
   只装自己 iPad 自用，免费个人账号也可以（证书 7 天）。
3. **签名**：Xcode 里选 Team、把 Bundle ID 从占位改成自己的唯一 ID、
   开 Background Modes → Audio。
4. **音源核对清单**（README §音源请求核对清单，约半小时到一小时的活）：
   搜索/推荐/网易歌词端点、QQ 与网易解析参数与响应字段、登录接口。
5. **真机测试**（iPad）：搜索、播放、歌词同步、续播、下载三选一、后台播放。
6. **正式 App 图标**（1024×1024 PNG）。

## 下一步

1. 用户在 Mac 上按 README 走通编译与真机安装（步骤 1–5）。
2. 做音源核对清单，联调搜索/播放/下载（先不登录跑公开请求，再接登录）。
3. 接登录 UI（QQ/网易扫码登录），替换正式图标与包名。
4. 出第一个 TestFlight 或自签 IPA，在 iPad 上完整测一遍 v1 功能。
5. 再定 v2：汽水音乐、听歌识曲、MD5 校验、歌单/收藏等。

## 2026-11-26：GitHub Actions 未签名编译

- 工程推到私有仓库 `DMZlinzong/JuheMusic-Build` 的 `ios/` 目录，
  工作流 `.github/workflows/ios.yml`：Mac runner + Xcode 26，
  生成占位图标后编未签名 IPA，成品作为 Actions Artifact 下载，
  自己设备上用 AltStore / Sideloadly 拿 Apple ID 自签安装（7 天）。
- 仓库里不存 PNG 图标（快照推送只能传 UTF-8 文本），
  编译时跑 `tools/gen_icons.py ios` 生成；该脚本已改成可传工程根目录参数，
  本地不传参数仍是老行为，生成结果与之前逐字节一致。
- CI 在这边没跑过，第一次跑通以 Actions 页面结果为准。
