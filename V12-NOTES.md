# iOS v12 NOTES

## 目标
修用户 2026-11-27 20:53 在 v11 上报的两个 bug（iPhone 17 Pro Max，附截图）：
- ① 点 QQ 音乐扫码会闪退（码还没出来就闪退）。
- ② 主页点了一首推荐后，底部迷你播放条挡住了导航栏（首页/下载/设置不见了）。
只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v12”。

## Step 1 — Bug 1 闪退审计（静态，未复现出确定崩溃点）

入口链：设置页“登录”(QQ) → sheet 弹出 QRLoginView → onAppear 调
`LoginService.startLogin(source: .qq)` → `qqLoginFlow()`（LoginService.swift ~327）→
`SourceEndpoints.qqMusicQRCreateRequest()` → `urlSession.data(for:)` →
`parseMusicQRCreateResponse` → `state = .waitingForScan` → `QQMusicQRSubscription().waitForAuthorization(...)`（MQTT）。

逐段核查结果：
- CreateQRCode 请求构造（MusicSourceAPI.qqMusicQRCreateRequest / qqLoginComm /
  qqLoginMusicRequest）：字典全是 String/Int，`JSONSerialization.data` 不会抛；
  URL 用 guard（`URL(string:) else throw`），无 trap。唯一 `!` 是 `qqLoginComm`
  里的 `tmeLoginType!`（else 分支里 tmeLoginType 必非 nil，逻辑上安全，但仍是 `!`）。
- `parseMusicQRCreateResponse`：全程 guard（JSON / code / qrcodeID / base64 /
  `UIImage(data:)`），任一不对返回 nil，不 trap。
- 状态更新：`state`/`statusDetail` 的赋值全在 `MainActor.run` / `Task { @MainActor }` 里，
  无后台线程直接改 @Published。
- MQTT 报文（QQMusicQRSubscription.swift）：`extractPacket` / `ByteReader` /
  `isConnackSuccess` / `isSubackSuccess` / `parsePUBLISH` 全部有长度 guard，
  `Data[range]` 的上下界都经 `reader.offset` / `buffer.count` 校验；`appendVarInt` /
  `appendUTF8` 对实际用的短串（qrcodeID、topic、属性键值）不会溢出；`varInt` 最多读
  4 字节后返回 nil。未发现越界读写。
- 全工程 `!` / `as!` / `try!` 扫查（Python）：无 `as!`、无 `try!`；`!` 只剩 12 处，
  其中在 QQ 登录入口链上的是：`QQMusicQRSubscription.swift:38` 的 wss URL `!`、
  `MusicSourceAPI.swift:379` 的 `tmeLoginType!`、兜底 ptlogin 路的
  `LoginService.swift:464` ptqrshow URL `!` 与 `:539` ptqrlogin `URLComponents(...)!`、
  `MusicSourceAPI.swift:479` 的 `hex.randomElement()!`。其余是启动期配置 URL 与
  目录 `.first!`（有效字面量/标准目录，逻辑上不会空）。

结论：静态审计**没有找到一个能确定复现的 trap**。最可疑的仍是未经真机验证的手写
MQTT 握手（URLSessionWebSocketTask + 任务组 + 原始报文解析），它在 QR 状态刚置位后
立即跑，崩在那里看起来就是“码还没出来就闪退”。按任务要求做防御性加固：
入口链上不再留任何 `!`，MQTT 握手任意失败（含非 SubscriptionError，如网络层
URLError）一律兜底走 ptlogin 码，不再拿新码重试烧码。**注意：防御性加固不等于已定位
崩溃根因，真机仍需用户验证 v12 点 QQ 音乐扫码还闪不闪；若还闪，需拿崩溃日志再查。**

## Step 2 — Bug 1 加固（已做）

- `QQMusicQRSubscription.swift` `waitForAuthorization`：`URL(string: "wss://…")!`
  改为 `guard let wsURL = URL(string: …) else { throw SubscriptionError.connectFailed }`，
  再建 `URLRequest(url: wsURL)`。URL 万一非法也只走 connectFailed → 兜底 ptlogin。
- `MusicSourceAPI.swift` `qqLoginComm`：`comm["tmeLoginType"] = tmeLoginType!`
  改为 `if let loginType = tmeLoginType { comm["tmeLoginType"] = loginType }`，
  去掉 `!`（CreateQRCode 传 nil 时不写该键，Login 传 6 时写 6，行为不变）。
- `LoginService.swift` `qqPtloginFlow`：ptqrshow 的 `URL(string: …)!`
  改为 `guard let qrshowURL = URL(string: …) else { return fail("二维码获取失败，请重试") }`。
- `LoginService.swift` `qqPollOnce`：`URLComponents(string: …)!`
  改为 `guard var components = URLComponents(string: …) else { return .failed("登录暂时不可用，请重试") }`。
- `MusicSourceAPI.swift` `randomGUID`：`hex.randomElement()!` 改为
  `hex.randomElement() ?? "a"`（hex 是非空字面量，本来就不会空，纯防御）。
- `LoginService.swift` `qqLoginFlow` 的 MQTT `do/catch`：通用 `catch { continue }`
  改为先判 `Task.isCancelled` 再置 `musicQRFailedEarly = true` 并 break——
  握手抛非 SubscriptionError（如 URLError/取消之外的网络错）说明这条路在本机走不通，
  直接兜底 ptlogin，不再换码重试烧码。`timedOut` / `disconnected` 仍换码重试（原逻辑不变）。
- 其余：CreateQRCode / 解析 / 状态更新 / MQTT 报文解析本身已全是 guard，未动。

## Step 3 — Bug 2 迷你播放条挡导航栏（已做）

- 根因：`ContentView`（JuheMusicApp.swift）把 `.safeAreaInset(edge: .bottom) { MiniPlayerBar }`
  直接挂在 `TabView` 上。TabView 的 tab bar 本就占底部安全区，safeAreaInset 的内容会叠在
  tab bar 的位置上把它盖住（用户截图：底部只有迷你条，首页/下载/设置全不见了）。
- `MiniPlayerBar`（PlayerView.swift）本身没问题：`if let song = playback.currentSong`
  才渲染，无歌时是 EmptyView（零高度）；有歌时约 56pt 高、`.ultraThinMaterial` 背景。
- 修复：`ContentView` 改成 `VStack(spacing: 0) { TabView {…}; MiniPlayerBar(showPlayer:) }`，
  删掉 `.safeAreaInset`。无歌时迷你条零高度，TabView 占满屏、tab bar 在最底；有歌时迷你条
  占自身高度贴底，TabView（含 tab bar）被顶到它上方，tab bar 始终可见可点。
  `.fullScreenCover` 仍挂在外层 VStack 上。未隐藏 tab bar，未动 MiniPlayerBar 内部。
- 未验证：本机无 Xcode/真机，靠布局语义核对；等用户装 v12 点推荐歌确认 tab bar 还在不在。

## Step 4 — 版本号（已做）

- `SettingsView.swift`：第 20 行与第 88 行的 “iOS 版 v11” → “iOS 版 v12”（顶部版本号行
  与“关于”段文案各一处）。其余 v11 内容（网易安卓-header 主路 + EAPI 兜底、QQ ptlogin
  兜底、App-confirm-only 规则）未动。

## 未验证 / 风险（实话）

- 本机无 Xcode，全部代码只做了人工对照检查（无编译）；括号平衡与引用已过，见下。
- Bug 1 的崩溃根因静态未复现：加固去掉了入口链全部 `!` 并让 MQTT 任意失败兜底 ptlogin，
  但若真机还闪，需用户提供崩溃日志（设置 → 隐私 → 分析与改进 → 分析数据里的
  JuheMusic 崩溃记录，或复现时记下闪退前最后一步）才能定位。
- Bug 2 只改了布局结构，未在真机验证；若 tab bar 仍被盖，需截图再看。
- 网易登录仍是 v11 的安卓-header 主路 + EAPI 兜底，未动；限流到 2026-11-28 12:30 才能测。

## 给用户测的清单（等 IPA 装上后）

1. QQ：设置 → QQ音乐“登录”→ 应出 QQ 音乐码，不闪退；用 QQ 音乐扫一扫扫码 → 点确认 →
   应登录成功；若 MQTT 连不上会自动切 ptlogin 码（或点“换用 QQ 扫码（旧）”手动切）。
2. 主页点一首推荐歌：底部迷你条出现后，下面的 首页/下载/设置 tab bar 必须还在、能点。
3. 设置页应显示“iOS 版 v12”。
