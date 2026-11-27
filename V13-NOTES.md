# iOS v13 NOTES

## 目标
修用户 2026-11-27 21:19 在 v12 上报的三个问题（iPhone 17 Pro Max，iOS 27.3）：
- ① 播放条位置：用户 21:21 附截图要求把播放条移到导航栏上面（v12 的 VStack 是导航栏在上、播放条贴底；用户要反过来：播放条在导航栏上方、导航栏贴底）。
- ② 还是闪退：扫码一次二维码后，点“重试”或退出重开扫码界面有几率闪退。
- ③ 用 QQ 音乐扫二维码会跳转到下载 QQ 界面（说明显示的是 ptlogin 码而非 QQ 音乐码，QQ 音乐码那条路在静默失败后兜底到了 ptlogin）。
只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v13”。

## Step 0 — 调查结论（smali 核实）

### Bug 3 根因已定位：CreateQRCode / Login 的请求体键名错了
- 安卓 `QqDirectMusicClient.cgi`（smali ~7506）组装请求体时，键名 = `module + "." + method`，即 CreateQRCode 的键是 `"music.login.LoginServer.CreateQRCode"`、Login 的键是 `"music.login.LoginServer.Login"`；响应也按同键名回包（`cgi` 尾部取 `json.get(module + "." + method)`，`firstText` 递归找字段）。
- iOS v11 沿用了播放接口（GetVkey）的 `req_0` 键名，注释里“req_0 同样会被接受”只是未经核实的假设。GetVkey 用 req_0 能播（播放已验证），但登录模块显然不认 req_0：服务端要么直接拒（非 2xx 或 code 非 0），要么回包不在 req_0 下，iOS 的 `parseMusicQRCreateResponse` 全程 guard → 返回 nil → 静默兜底 ptlogin。用户看到的始终是 ptlogin 码，QQ 音乐一扫就跳 QQ 下载页——与 v12 的用户实测完全吻合。
- 其余请求细节已逐项核对过 smali，无差异：comm（common ~12924 默认值 + override `{ct: 23, cv: 0}`，CreateQRCode 时 credential 为空所以不加 `qq`/`authst`/`tmeLoginType`）、param（tmeAppID=qqmusic, ct=11, cv=7658, v=7658）、UA（`QQMusic 2005000982(android 15) (Phone)`，cgi$default 默认值）、Referer（`https://y.qq.com/`）、裸 URL 无 query、无 Cookie。Login 的 param（musicid / qrCodeID / token）与 comm override（tmeLoginType=6）也已核对（~11417）。
- 修复：两处请求体键名改成安卓同款（CreateQRCode / Login）；解析时先按模块键名找、再兼容 req_0、最后按安卓 `firstText` 在整棵 JSON 树里递归找；base64 解码加 `.ignoreUnknownCharacters` 容忍空白换行。

### Bug 2 根因已定位：cookieJar 多线程竞态（Dictionary 并发读写 → 崩溃）
- `LoginService.cookieJar` 是普通 `[String: String]`，却被三条线程同时碰：主线程（`startLogin`/`startQQPtloginLogin` 里的 `cookieJar = [:]`）、登录流程任务（协作池线程：`qqPollOnce` 读 `cookieJar["qrsig"]`、`qqMusicQRLogin` 写 uin/key、803 回调写 cookie）、URLSession delegate 回调（`captureCookies`，delegate 队列线程，在每次响应后写 Cookie）。
- 重试/重开时，`startLogin` 在主线程 `cookieJar = [:]`，而旧任务可能正好在 `qqPollOnce` 读 qrsig 或在 `captureCookies` 写 Cookie——Dictionary 并发读写即内存破坏（EXC_BAD_ACCESS），间歇出现，正好是用户说的“有几率闪退”。这是静态审计能找到的确定崩溃点（v12 审计漏了它，只查了 `!` 和报文越界）。
- 另外的并发问题：`cancel()` 只 `pollTask?.cancel()` 不等旧任务停下，新任务立即启动，两轮流程会同时跑（都改 state、都碰 cookieJar）。`startLogin` 里的 `cancel()` 与 `loadingKey` 两个 `Task { @MainActor in }` 是按创建顺序进主线程队列，顺序没问题，但旧任务的 `fail()` 也是 fire-and-forget 的 MainActor 任务，存在旧状态覆盖新状态的窗口。
- 修复：① cookieJar 改成 NSLock 保护的计算属性（每次 get/set 各自加锁，返回/存入的都是独立副本，底层存储永不同时被两线程改；下标写是 get+set 两次加锁，极端并发下可能丢一个 Cookie——只影响登录成败不崩溃，失败后流程会重取）；② 新任务先 `await previous?.value` 等旧任务完全停下再跑流程（旧任务的 await 全部可取消：URLSession data / Task.sleep / socket.receive 都会响应取消，`Task.isCancelled` 检查点齐全，不会挂住）。

### Bug 1 布局推理（v11 教训 + v12 截图）
- v11 把 `.safeAreaInset(edge: .bottom) { MiniPlayerBar }` 直接挂 TabView 上：TabView 的安全区是整屏，tab bar（iOS 27.3 上是悬浮胶囊）叠在 TabView 内容区底部，inset 内容正好盖在胶囊位置上——用户实测 tab bar 消失。
- v12 改成 VStack(TabView + MiniPlayerBar)：tab bar 回来了，但在 TabView 底部、播放条在其下方贴底——用户要的是反过来（播放条在上、tab bar 贴底）。
- v13 做法：把 inset 下移到每个 tab 页的根视图（HomeView / DownloadsView / SettingsView，都是 NavigationStack 根）。TabView 会给每页一个已扣掉 tab bar 高度的安全区，页面的底部 inset 自然落在 tab bar 上方；无歌时 MiniPlayerBar 是 EmptyView（零高度），inset 为零，无视觉变化；有歌时约 56pt，页面的滚动内容也会被 inset 顶起，不会被播放条遮住。这是标准做法，与 v11 的区别是 inset 的宿主从 TabView 换成了页——TabView 本身的安全区不扣 tab bar，页的安全区扣。
- 未验证：本机无 Xcode/真机，靠布局语义核对；等用户装 v13 点推荐歌确认播放条在导航栏上方、导航栏贴底可点。

## Step 1 — Bug 1 播放条移到导航栏上面（已做）
- `JuheMusic-iOS/JuheMusicApp.swift` `ContentView`：去掉 `VStack(spacing: 0) { TabView; MiniPlayerBar }`，改成 TabView 直挂 body，`MiniPlayerBar` 改挂在每个 tab 页根视图的 `.safeAreaInset(edge: .bottom)` 里（HomeView / DownloadsView / SettingsView 各一处）。无歌时 MiniPlayerBar 是 EmptyView（零高度），inset 为零；有歌时约 56pt，落在 tab bar 上方，tab bar 贴底可点；页面的滚动内容也会被 inset 顶起，不会被播放条遮住。`.fullScreenCover` 仍挂在 TabView 外层。未动 MiniPlayerBar 内部，未隐藏 tab bar。
- 未验证：本机无 Xcode/真机，靠布局语义核对（见 Step 0 的 Bug 1 推理）；等用户装 v13 点推荐歌确认。

## Step 2 — Bug 2 重试/重开扫码界面偶发闪退（已做）
- `JuheMusic-iOS/Services/LoginService.swift`：
  - `cookieJar` 改成 NSLock 保护的计算属性（`_cookieJar` 存值，get/set 各自加锁，返回/存入独立副本）。根因见 Step 0：主线程、流程任务、URLSession delegate 回调三条线程同时读写普通 Dictionary，重试/重开时 `cookieJar = [:]` 与旧任务的读/写撞上即 EXC_BAD_ACCESS。调用点一处未动（全部走计算属性自动加锁）。下标写是 get+set 两次加锁，极端并发下可能丢一个 Cookie（只影响登录成败、不崩溃）。
  - `startLogin` / `startQQPtloginLogin` 不再只 `cancel()` 就起新任务：先取走旧 `pollTask` 并取消，新任务 `await previous?.value` 等旧任务完全停下、再判 `Task.isCancelled`，然后才跑流程。旧任务的 await 全部可取消，不会挂住。`cancel()`（取消按钮用）本身未动——它只发取消信号，旧任务随后按检查点自行退出。
- 未验证：本机无 Xcode/真机，无法复现崩溃；根因是静态审计定位的唯一内存安全违规，崩溃日志仍可最终确认。等用户装 v13 反复点重试/退出重开扫码界面确认。

## Step 3 — Bug 3 QQ 音乐扫码跳 QQ 下载页（已做）
- 根因（smali 核实，见 Step 0）：CreateQRCode / Login 请求体键名用了播放接口的 `req_0`，登录模块不认，解析失败后静默兜底 ptlogin；其余请求细节（comm、param、UA、Referer、裸 URL、无 Cookie）与安卓逐项核对过，无差异。
- `JuheMusic-iOS/Services/MusicSourceAPI.swift`：`qqMusicQRCreateRequest` 键名 → `"music.login.LoginServer.CreateQRCode"`；`qqMusicQRLoginRequest` 键名 → `"music.login.LoginServer.Login"`。其余（comm、param、头）未动。
- `JuheMusic-iOS/Services/LoginService.swift`：
  - `parseMusicQRCreateResponse` 重写：先按模块键名找、再兼容 req_0；code 非 0 即拒单；严格路径（data.qrcodeID / qrcode）找不到时，按安卓 firstText 在整棵 JSON 树里递归找；新增 `firstText(in:key:)` 与 `qrImage(from:)`（base64 解码加 `.ignoreUnknownCharacters` 容忍空白换行）。
  - `qqMusicQRLogin` 的响应查找：先按 `"music.login.LoginServer.Login"`、再兼容 req_0。
  - 兜底可视化：新增 `@Published qqShowingPtlogin`（默认 false；QQ 音乐码显示时 false，ptlogin 码显示时 true；startLogin 重置 false，startQQPtloginLogin 置 true，cancel 重置 false）。`qqLoginFlow` 兜底进 ptlogin 前在 MainActor 里置 `qqShowingPtlogin = true` 并写状态文案“QQ 音乐码获取失败，已显示 QQ 扫码（旧）”；`qqPtloginFlow` 出码时同样置 true。
- `JuheMusic-iOS/Views/QRLoginView.swift`：QQ 提示文案按 `qqShowingPtlogin` 分两支（QQ 音乐码：用 QQ 音乐扫；ptlogin 码：请用 QQ App 扫，QQ 音乐扫它会跳下载页）；“保存二维码并打开 QQ 音乐 App”按钮只在 QQ 音乐码时显示（ptlogin 码存相册再用 QQ 音乐扫只会跳下载页）；“换用 QQ 扫码（旧）”按钮在已显示 ptlogin 码时隐藏。ptlogin 兜底保留，未删任何登录路径。
- 未验证：本机无 Xcode/真机，无法调 musicu.fcg；键名是 smali 核实的唯一差异，修完后 QQ 音乐码应能正常出码。等用户装 v13：扫码页应先出 QQ 音乐码（状态文案“用 QQ 音乐 App 扫码登录”），用 QQ 音乐扫应进确认页不再跳下载；若仍兜底 ptlogin，状态文案会明说。

## Step 4 — 版本号（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：第 20 行与第 88 行的“iOS 版 v12”→“iOS 版 v13”（顶部版本号行与“关于”段文案各一处）。其余 v12 内容（网易安卓-header 主路 + EAPI 兜底、QQ ptlogin 兜底、MQTT 握手失败兜底）未动。网易登录未动。

## 未验证清单（等真机）
1. 播放条位置：点推荐歌后，播放条应在导航栏上方、导航栏贴底可点（布局语义核对，未真机验证）。
2. 闪退：反复点“重试”/退出重开扫码界面，不应再闪退（cookieJar 竞态是静态审计的确定根因，崩溃日志仍可最终确认）。
3. QQ 音乐码：扫码页应先出 QQ 音乐码，用 QQ 音乐扫应进确认页不再跳下载；若仍兜底 ptlogin，状态文案会明说“QQ 音乐码获取失败，已显示 QQ 扫码（旧）”。
4. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v13 无关，未动）。
