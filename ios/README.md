# 聚合音乐 iOS 版（JuheMusic-iOS）v1

iPhone + iPad 通用的聚合音乐 App，从头重写的第一版。功能对标安卓手机版，
但只做 iOS 上合理的第一版。

> **先说清楚的三件事**
>
> 1. **这里没有 IPA。** 这台机器是 Linux，没有 macOS、没有 Xcode、没有 iOS SDK，
>    做不出能安装的 IPA，也不要把它当成已编译好的包。本仓库只有工程源码。
> 2. **iPad 不能编译。** iPad 是测试设备（能装、能跑、能测），但 iPadOS 上没有 Xcode，
>    编译签名出 IPA 必须在 Mac 上做。下面 §在 Mac 上编译出 IPA 是完整步骤，
>    照着做就能出 IPA。没有自己的 Mac 也可以用 GitHub Actions 的 Mac runner
>    编译，见 §没有 Mac：用 GitHub Actions 编译出未签名 IPA。
> 3. **App Store 审核很可能不通过。** 多音源聚合走非官方接口（QQ / 网易），
>    苹果大概率以版权/第三方接口为由拒绝上架。主走自签 / TestFlight 分发，
>    不要把上架 App Store 当成默认路线。

## v2 功能清单

| 功能 | 状态 | 说明 |
|---|---|---|
| 搜索：QQ音乐、网易云 | 已实现（端点已核实） | 关键词搜索，400ms 防抖；音源可切换 |
| 播放：AVPlayer、后台播放、锁屏/控制中心 | 已实现 | 后台音频 + Now Playing + 耳机线控/远程命令 |
| 首页推荐 | 已实现（端点已核实） | 网易走新歌推荐；QQ 推荐未核实，走本地快捷搜索兜底 |
| 推荐按钮自适应 | 已实现 | 窄屏自动退成横向滚动，按钮永远可点（安卓折叠屏小屏看不见按钮的同款问题，iOS 侧用 `ViewThatFits` 解掉） |
| 歌词：LRC 解析与同步显示 | 已实现 | 解析器是完整实现；点歌词行可跳转 |
| 下载：音频/封面/歌词分开选，默认只勾音频 | 已实现 | 与安卓手机版 v6 的思路一致；保存到沙盒 Documents/JuheMusic |
| 打开 App 继续上次播放 | 已实现 | 队列快照 + 进度持久化，启动恢复一次 |
| 扫码登录：QQ / 网易 | 已实现（真机待验） | 设置页点登录出二维码扫码；会话只存 Keychain |
| 设置顶部版本号“iOS 版 v2” | 已实现 | iOS 版独立计数，从 v1 开始 |
| iPhone + iPad 通用（Universal） | 已实现 | `TARGETED_DEVICE_FAMILY = 1,2`；各页按尺寸自适应 |

## 未做清单（v1 明确不做）

- **方向盘切歌、开机自动播放、车机 HUD**：安卓/车机专属，iOS 没有。
- **汽水音乐**：安卓侧下载后端只支持网易/QQ，汽水连下载入口都没有，iOS v1 不做。
- **听歌识曲**（安卓 assets 里的 recognition/afp.js + wasm）：不在 v1 范围。
- **网易 AI 母带 / 原创 USB 引擎**（assets 里的 netease-ai-master-codec.js、original-usb）：不在 v1 范围。
- **QQ/网易扫码登录页**：登录态存储（Keychain）已实现，登录 UI 目前是占位提示，
  需按 §音源请求核对清单把登录接口对上后再接。
- **MD5 校验**：安卓下载流程有 MD5 校验；CryptoKit 没有 MD5，v1 先不做，
  下载完整性由 URLSession 传输层保证。

## 架构

```
JuheMusic-iOS/
  JuheMusicApp.swift          App 入口（@main）：装配依赖、启动恢复、进后台写快照
  Info.plist                  后台音频（UIBackgroundModes=audio）、横竖屏、显示名“聚合音乐”
  Models/                     数据模型：Song / MusicSource / AudioQuality / AudioSource、
                              LyricLine / ParsedLyrics、DownloadOptions、QueueSnapshot
  Services/
    MusicSourceAPI.swift      音源协议 + QQ/网易请求构造 + 响应解码（核心，见下）
    AudioSourceResolver.swift 解析管线：缓存 → 播放解析 → 离线回退（复用播放侧解析链）
    PlaybackService.swift     AVPlayer 封装 + 队列 + 续播 + 锁屏/控制中心
    QueueStore.swift          队列快照持久化（JSON 文件，对标安卓 Room 单行快照）
    DownloadService.swift     分选下载（音频/封面/歌词）+ 进度 + 任务去重
    LyricsService.swift       LRC 解析（完整实现）+ 获取 + 序列化
    SessionStore.swift        登录态（Keychain）+ 下载任务 ownerKey
    RecommendationsService.swift  推荐加载 + 本地兜底
  ViewModels/
    HomeViewModel.swift       搜索防抖 + 音源切换 + 推荐加载
  Views/
    HomeView.swift            搜索 + 推荐（自适应布局）
    PlayerView.swift          全屏播放器 + 迷你播放条（自适应：窄屏纵向 / iPad 左右分栏）
    LyricsView.swift          歌词同步显示 + 自动滚动 + 点行跳转
    QueueView.swift           播放队列
    DownloadsView.swift       已下载文件列表
    SettingsView.swift        设置（顶部“iOS 版 v1”）
    DownloadOptionsSheet.swift  下载三选一弹窗
  Resources/Assets.xcassets   App 图标（占位纯色图，见 §换正式 App 图标）、AccentColor
```

技术路线：SwiftUI + AVPlayer（音频播放与后台播放）+ URLSession（网络）
+ 文件存储持久化（队列快照用 JSON 文件，不用 SwiftData——理由见
`Services/QueueStore.swift` 开头注释：快照是单行整体读写的数据，文件最直接，
且与安卓侧“一份快照 JSON”的语义一一对应）。

包名：占位 `com.example.juhemusic.ios`，正式包名要与用户确认后再改
（改一处：target → Signing & Capabilities → Bundle Identifier）。

## 音源请求：已核实的部分与待核对的部分

**已核实**（安卓 smali + 2026-11-27 凌晨的实测，核对过程与原始响应见
`V2-NOTES.md`）：

- **网易中继已纠正：`https://cm.bileizhen.top/cm/`**（v1 用的
  `https://api.bileizhen.top/api/netease` 实测返回“API 接口不存在”）。
- 网易搜索：中继 `ncm/cloudsearch?keywords=&type=1&limit=`，返回
  `{"result":{"songs":[...]}}`，字段 id / name / dt（毫秒）/ ar[].name /
  al.name / al.picUrl。
- 网易歌词：中继 `ncm/lyric?id=`，返回结构化歌词
  `{"lines":[{"t":毫秒,"txt":"..."}]}`，iOS 侧转成 LRC。
- 网易推荐：中继 `ncm/personalized/newsong`（免登录），返回
  `{"result":[{"song":{...}}]}`；每日推荐与歌单推荐需登录。
- **网易播放：中继 `ncm/song/url?id=&level=`，实测未登录返回“未登录”——
  必须登录**（v1“未登录公开请求可播”是错的）。登录走中继专用入口
  `ncmbind/qr/key` → `ncmbind/qr/check`（通用转发被拒）。
- QQ 搜索：`https://c.y.qq.com/soso/fcgi-bin/client_search_cp?w=&format=json&n=&p=`，
  字段 songmid / songname / singer[].name / albumname / interval /
  albummid / media_mid / strMediaMid。
- QQ 歌词：`https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg`，
  **必须带 `Referer: https://y.qq.com/portal/player.html` 与 g_tk=5381**，
  否则 retcode -1310；lyric 字段是 base64。
- **QQ 播放：不走 `song/url`，走 `https://u.y.qq.com/cgi-bin/musicu.fcg` POST**
  （`music.vkey.GetVkey` / `UrlGetVkey`，filename = 前缀 + songmid +
  mediaMid + 后缀；standard → C400(.m4a)，exhigh → C600）。**实测匿名请求
  purl 为空 / 10006——QQ 播歌大概率也要登录**，已按 smali 原样构造
  （登录后的 uin / Cookie），真机登录后验证。
- QQ 推荐：安卓侧推荐路由挂在哪个 host 上，smali 里没能核实——QQ 推荐
  走本地快捷搜索兜底（`RecommendationsService.localFallback`），不发猜测请求。
- 登录：QQ 走 ptlogin2（ptqrshow 取码 + hash33 + ptqrlogin 轮询 + check_sig，
  appid 716027609，参数见 `Services/LoginService.swift`）；网易走中继 ncmbind
  扫码（二维码内容 `https://music.163.com/login?codekey=<key>`）。两家登录态
  都只存 Keychain，不写账号密码；登录失败/未登录时继续走未登录公开请求，
  不崩不卡。

**真机验证前仍未知**（本机实测受限，见 `V2-NOTES.md`）：

1. 网易中继 qr/key 在本机一律返回“未登录”（原因未定位），真机扫码登录
   是否走得通待验。
2. QQ ptqrlogin 轮询在本机返回 403（网关拦截），真机待验。
3. QQ / 网易登录后的播放地址（purl / song/url）是否出真地址，真机登录后验。

## 没有 Mac：用 GitHub Actions 编译出未签名 IPA

工程已推到 GitHub 私有仓库 `DMZlinzong/JuheMusic-Build` 的 `ios/` 目录，
`.github/workflows/ios.yml` 会在每次推送到 `main`（改了 `ios/` 下的文件）
或手动触发时自动编译，不用自己的 Mac。

### 怎么做

1. 打开仓库 → Actions → 选 `Build iOS IPA (unsigned)` → 点 `Run workflow`
   （也可以直接 push 一次 `ios/` 下的改动，编译自动跑）。
2. 等跑完（几分钟），在那次运行页面的底部 Artifacts 里下载
   `JuheMusic-iOS-unsigned.ipa`。

### 拿到未签名 IPA 后怎么装到自己的 iPad / iPhone

这个 IPA 是**未签名**的，不能直接装。只装自己设备的话，用
[AltStore](https://altstore.io) 或 Sideloadly，拿自己的 Apple ID
免费签名安装：证书有效期 7 天，到期后重新签一次即可。
不需要付费开发者账号，也不用上架 App Store。

### 注意事项

- 编译用的是 GitHub 的 Mac runner（macOS + Xcode 26），
  私有仓库每月有免费额度，偶尔编一两次够用。
- 图标是占位纯色图：仓库里不存 PNG，编译时由 `tools/gen_icons.py`
  自动生成；换正式图标见 §换正式 App 图标。
- 如果编译失败，先看 Actions 日志里的 `xcodebuild` 错误，
  把错误文本发回来修；常见原因是 Xcode 版本或 Runner 镜像变了。

## 在 Mac 上编译出 IPA（完整步骤）

### 准备

- 一台 Mac（Apple Silicon 或 Intel，macOS 14 及以上），磁盘至少留 20 GB。
- Xcode 16.x：Mac App Store 里搜 Xcode 下载安装（自带 iOS 17 SDK，
  本工程的 `IPHONEOS_DEPLOYMENT_TARGET = 17.0`）。
- Apple ID；用于 TestFlight / 正式分发需要加入 Apple Developer Program
  （$99/年，[developer.apple.com](https://developer.apple.com) 注册）；
  只装到自己的 iPad 上自用，免费个人账号也可以（见步骤 6c，有效期 7 天）。
- 一台 iPad（测试设备）：用数据线连 Mac。

### 步骤

**1. 把工程拷到 Mac**

把 `ios-app` 整个文件夹拷到 Mac（U盘 / AirDrop / 网盘都行），
里面要有 `JuheMusic-iOS.xcodeproj` 与 `JuheMusic-iOS/` 两个部分。

**2. 打开工程**

双击 `JuheMusic-iOS.xcodeproj`，用 Xcode 打开。
首次打开如果提示 “Trust the authors”，点信任。

**3. 签名：选 Team、改 Bundle ID**

- 左侧选中 `JuheMusic-iOS` 工程 → 选中 target `JuheMusic-iOS` →
  顶部选 `Signing & Capabilities`。
- `Team`：选你自己的 Apple Developer 账号（没有就点 Add Account 登录 Apple ID）。
- `Bundle Identifier`：把占位 `com.example.juhemusic.ios` 改成你自己的唯一 ID，
  例如 `com.你的名字.juhemusic`（全网唯一，别人用过的会报错）。
- 勾上 `Automatically manage signing`（默认已勾）。
- 如果报红字（例如 Bundle ID 已被占用），换一个 ID 即可。

**4. 开 Background Modes（后台播放）**

- 还在 `Signing & Capabilities` 页，点左上角 `+ Capability` →
  选 `Background Modes`。
- 勾上 `Audio, AirPlay, and Picture in Picture`。
- `Info.plist` 里已经写了 `UIBackgroundModes = audio`，这一步是让 Xcode
  生成配套配置，两边要一致，缺了这一步锁屏/后台播放会断。

**5. 装到 iPad 上跑起来（先验证能跑，再出 IPA）**

- iPad 用数据线连 Mac，iPad 上点“信任此电脑”。
- Xcode 顶部设备栏选你的 iPad（不是模拟器）。
- 菜单 `Product → Run`（⌘R）。第一次会在 iPad 上装 App。
- iPad 上首次打开如果提示“不受信任的开发者”：
  iPad → 设置 → 通用 → VPN 与设备管理 → 找到你的 Apple ID → 点信任。
- 验证：搜一首歌能播、歌词能滚动、退出重进能续播、下载三选一能下文件。

**6. 出 IPA（三条路，任选一条）**

先把顶部设备栏从 iPad 换成 **`Any iOS Device (arm64)`**，
再菜单 `Product → Archive`，等编译完成弹出 Organizer，
选中刚生成的 Archive 点右侧 `Distribute App`：

- **a. TestFlight（推荐，付费开发者账号）**
  选 `TestFlight & App Store` → 一路 Next 上传到 App Store Connect →
  去 [App Store Connect](https://appstoreconnect.apple.com) → TestFlight 里
  加测试员（自己的 Apple ID 即可），iPad 装 TestFlight App 即可安装测试版。
  注意：TestFlight 的包苹果也要过一轮审核（Beta Review），
  多音源聚合很可能在这里就被卡住（见顶部风险提示），被卡住就走 b 或 c。
- **b. Ad Hoc / Development（付费开发者账号）**
  选 `Ad Hoc`（或 `Development`）→ 选证书与描述文件 → 导出得到 `.ipa`。
  Ad Hoc 需要先在开发者后台把 iPad 的 UDID 注册进设备列表；
  导出的 ipa 可用 Apple Configurator 或爱思助手装到已注册的设备上。
- **c. 免费个人账号自签（不花钱，只装自己设备）**
  不用 Archive：直接用步骤 5 的方法 `Product → Run` 装到 iPad 上，
  证书有效期 7 天，到期后在 Xcode 里重新 Run 一次即可。
  也可以 Archive 后选 `Development` 导出 ipa，再用
  [AltStore](https://altstore.io) 或 Sideloadly 自签安装到 iPad。
  个人免费账号不能用于 TestFlight，也不能分发给别人。

**7. 换正式 App 图标**

当前图标是占位纯色图。准备一张 1024×1024 的 PNG（不要带圆角与透明），
在 Xcode 里打开 `Assets.xcassets → AppIcon`，把图拖到 `App Store iOS 1024pt`
那格，Xcode 会自动生成各尺寸。或者直接替换
`Resources/Assets.xcassets/AppIcon.appiconset/` 下的 PNG 文件后重新编译。

### 常见问题

| 现象 | 原因 / 做法 |
|---|---|
| 签名处报红 “Bundle Identifier is not available” | ID 被别人占了，换一个 |
| 签名处报 “No signing certificate” | Team 没选对，或账号未登录；重选 Team |
| Archive 是灰的点不了 | 顶部设备栏还选着 iPad/模拟器，换成 Any iOS Device (arm64) |
| 装到 iPad 提示“不受信任的开发者” | iPad 设置 → 通用 → VPN 与设备管理 → 信任该 Apple ID |
| 后台/锁屏播着播着断了 | Background Modes 没开（步骤 4），或 iPad 省电模式 |
| 搜不到歌 / 播不了 | 先做 §音源请求核对清单；多半是端点参数没对上 |
| Xcode 提示 Swift 编译错误 | 把完整错误文本发回来，按错误修（本工程在本机未编译过，见 STATUS.md） |

## 版本号规则

- 设置顶部显示“iOS 版 v1”，iOS 版独立计数，从 v1 开始；
  与安卓手机版的 v6、车机版的 v1 各数各的，不要混在一起。
- 下次改版：文件名不用变，改 `Views/SettingsView.swift` 里的 “iOS 版 v1”
  字串，v2、v3 往上加。
