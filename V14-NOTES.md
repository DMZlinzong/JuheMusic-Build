# iOS v14 NOTES

## 目标
修用户 2026-11-27 21:40 在 v13 上报的四个问题（iPhone 17 Pro Max，iOS 27.3，附两张截图）：
- ① 还是有几率闪退。
- ② 播放条与导航栏重叠（v13 的 safeAreaInset 在悬浮胶囊导航栏上仍重叠）。
- ③ 首页显示“无法构造请求地址：https://c.y.qq.com/soso/fcgi-bin/client_search_cp”。
- ④ 扫码页仍显示 ptlogin 旧码（QQ 音乐码获取失败，v13 的键名修复没让 CreateQRCode 走通）。
只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v14”。

## Step 0 — 调查结论（实测 + smali 核实）

### Bug 4 根因已定位（实测）：MQTT 首次连接必被 0x9D 拒，安卓靠重试 3 次才连上
- CreateQRCode 请求本身没问题：本机 curl 原样发 v13 的请求体（comm ct23/cv0 + 键名 music.login.LoginServer.CreateQRCode），服务端回 HTTP 200、code 0，带有效 qrcodeID 与 base64 码图。v13 的键名修复是对的，取码不失败。
- 真正失败在 MQTT 握手：本机用 Python 复现 iOS 的 WebSocket + 手写 CONNECT 报文（与 QQMusicQRSubscription.buildCONNECT 逐字节同款），服务端 WebSocket 升级 101 通过，但 CONNACK 原因码恒为 **0x9D = 157（Server moved）**，附 Server Reference（0x1C）指向内网地址 11.168.20.203:29001。换新鲜 qrcodeID、换 UUID clientId（安卓同款）、换 keepAlive 45、加 Sec-WebSocket-Protocol: mqtt，全部仍是 0x9D——与 CONNECT 参数无关，是该端点负载均衡的固定行为：首次连接先被重定向。
- 安卓 `QqMusicQrSubscription.connect()`（smali）处理 0x9C/0x9D 的办法是**原地重试连接，最多 3 次**（0x2ee0=12000ms 等待；reasonCode ∈ {0x9c, 0x9d} 时 attempt++ 继续，否则抛错）。重试后连上。iOS 手写客户端把任意非零 CONNACK 都当 connectFailed，立刻兜底 ptlogin，从不重试——所以 QQ 音乐码永远走不到订阅那一步。
- 另两个与安卓的差异（同文件核实）：① Paho 的 clientId 是 `UUID.randomUUID().toString()`，iOS 用的是 topic 字符串；② Paho 的 keepAlive 是 45 秒，iOS 是 60 秒；③ 安卓 SUBSCRIBE 带用户属性 `authorization=tmelogin`、`pubsub=unicast`，iOS 的 SUBSCRIBE 属性段是空的（0x00）。三处都按安卓改齐。
- 修复：QQMusicQRSubscription 增加 0x9C/0x9D 错误（useAnotherServer/serverMoved）+ 正确解析 CONNACK 原因码（ByteReader 跳过变长 Remaining Length，不再假设原因码在第 3 字节）；waitForAuthorization 按安卓原样把 CONNECT 重试最多 3 次（每次失败都换一条新 WebSocket，因为非零 CONNACK 后服务端会断开连接）；SUBSCRIBE 加两个用户属性；clientId 改随机 UUID；keepAlive 改 45。qqLoginFlow 的失败原因进状态文案（见 Step 4）。

### Bug 3 根因已定位：`get` 拼路径时 QQ 基址无路径，缺前导 `/`
- `MusicSourceAPI.get`（~455）：`basePath = components?.path ?? ""`，QQ 基址 `https://c.y.qq.com` 的 path 是 `""`，`(basePath as NSString).appendingPathComponent("soso/fcgi-bin/client_search_cp")` 得 `"soso/fcgi-bin/client_search_cp"`（无前导 `/`），`URLComponents.url` 为 nil → 抛“无法构造请求地址”。网易中继基址有路径 `/cm`，拼出来是 `/cm/ncm/...`，所以没事。受影响的是所有走 `get` 且基址无路径的 QQ 调用：搜索（client_search_cp）是用户实测到的；歌词走 qqLyricURL（本身带完整路径，path 参数为空）不受影响；播放走 musicu.fcg POST 不受影响；推荐 QQ 本来就直接抛错走本地兜底。
- 修复：joined 拼好后若不以 `/` 开头就补一个 `/`（空路径时补成 `/`）。

### Bug 2 第二个竞态已定位：SessionStore.sessions 在后台线程写
- `SessionStore.sessions`（@Published Dictionary）被两条线程碰：`save` 由登录任务在后台线程调（LoginService.qqSaveSession / neteaseFinishLogin，登录成功时写会话），`session(for:)` 由主线程（PlaybackService.play、SettingsView）与后台线程（DownloadService.taskKey/runDownload）读。Dictionary 写/写竞态与后台线程触发 @Published（SwiftUI 明确禁止后台线程发布）都是 EXC_BAD_ACCESS/崩溃的已知成因，与 v13 修的 cookieJar 同类。触发窗口：登录成功存会话的瞬间正好在播歌/下载（读会话）或点退出登录（clear）——间歇出现，与用户说的“有几率闪退”吻合。
- 修复：`save`/`clear` 把 `sessions` 的改动派到 MainActor（Keychain 读写本身线程安全，留在原地）；读侧不改（只读不写，写侧已串行化）。`cancel()`/`startLogin` 里的 `self.source = ...` 只在 UI（主线程）调，不动。
- 另已审计未发现问题：全工程无 `as!`/`try!`；仅剩 3 处 `.first!` 都是标准系统目录（caches/documents/applicationSupport，恒存在）；PlaybackService（@MainActor）队列下标全有 guard/modulo；MQTT 报文解析全程长度 guard；`firstText` 递归深度受 JSON 层数限制；`urlSession` lazy 只在单路登录任务里首次访问。崩溃日志仍可最终确认（见未验证清单）。

### Bug 1 布局定论：不用系统 tab bar，改自定义底部栏
- v11 safeAreaInset 挂 TabView 会盖住悬浮胶囊 tab bar；v12 VStack 是播放条在 tab bar 下方；v13 safeAreaInset 下移到每页根视图，悬浮胶囊 tab bar 仍与播放条重叠（截图 2 实证）。三次都败在“系统 tab bar 是悬浮胶囊”这一点上。
- v14 做法：TabView 保留（各页 NavigationStack 状态不丢），但用 `.toolbar(.hidden, for: .tabBar)` 藏掉系统 tab bar，底部改成 VStack 里的确定性布局：内容 → MiniPlayerBar → 自定义 tab 行（首页/下载/设置三个按钮，切 selectedTab）。三段全是普通 VStack 顺序排列，零重叠可能；tab 行贴底可点；无歌时 MiniPlayerBar 是 EmptyView（零高度），tab 行直接贴内容下方。`.fullScreenCover` 仍挂外层 VStack。

## Step 1 — Bug 1 自定义底部栏（已做）
- `JuheMusic-iOS/JuheMusicApp.swift`（ContentView）：TabView 保留 + `.toolbar(.hidden, for: .tabBar)` 藏系统 tab bar；底部改 VStack 顺序布局：内容 → MiniPlayerBar → 自定义 tab 行（首页/下载/设置，`selectedTab` 切换，选中 accent 色、未选中 secondary）。删了 v13 每页的 `.safeAreaInset(edge: .bottom)`。MiniPlayerBar 无歌时是 EmptyView（零高度），tab 行直接贴内容下方。`.fullScreenCover` 仍挂外层 VStack。
- 风险：`.toolbar(.hidden, for: .tabBar)` 是 iOS 16+ 标准 API；iOS 27.3 上应可靠。真机验证见未验证清单 1。
## Step 2 — Bug 2 SessionStore 竞态（已做）
- `JuheMusic-iOS/Services/SessionStore.swift`：`save`/`clear` 把 `sessions` 的改动派到 MainActor（主线程直接写，后台线程走 `Task { @MainActor }`；Keychain 读写本身线程安全，留在原地）。`session(for:)`/`isLoggedIn` 只读不写，写侧串行化后不再有写/写竞态，不动。`startLogin`/`cancel` 里的 `self.source` 只在 UI（主线程）调，不动。
- 另已审计未发现问题（见 Step 0）：全工程无 `as!`/`try!`；仅剩 3 处 `.first!` 都是标准系统目录；PlaybackService（@MainActor）队列下标全有 guard；MQTT 报文解析全程长度 guard；`firstText` 递归深度受 JSON 层数限制。崩溃日志仍可最终确认——若真机仍闪退，需拿崩溃日志再查。
## Step 3 — Bug 3 get 路径前导 `/`（已做）
- `JuheMusic-iOS/Services/MusicSourceAPI.swift`（`get`，~455）：joined 拼好后若不以 `/` 开头就补一个 `/`（空路径时补成 `/`）。已核对全部 `get` 调用方：QQ 搜索（client_search_cp，之前坏）修好；网易搜索/解析/歌词/推荐（基址带 `/cm`）路径不变；QQ 歌词（path 为空）得 `/lyric/...` 不变；QQ 播放走 POST 不受影响。
## Step 4 — Bug 4 MQTT 0x9C/0x9D 重试 + SUBSCRIBE 属性 + 失败原因可见（已做）
- `JuheMusic-iOS/Services/QQMusicQRSubscription.swift`：① 新增 `SubscriptionError.useAnotherServer`（0x9C）/`.serverMoved`（0x9D）；② `isConnackSuccess`（固定 `packet[3]`）改成 `connackReason`（ByteReader 跳过变长 Remaining Length 后取原因字节），`run()` 按 0x00/0x9C/0x9D/其他分流；③ `waitForAuthorization` 外包重试循环（最多 3 次，0x9C/0x9D 时继续，其他错误立即抛），每次重试调 `waitForAuthorizationOnce` 新建一条 WebSocket（旧 socket 由 defer 关掉）；④ clientId 改随机 UUID（安卓 Paho 同款，topic 只用于 SUBSCRIBE）；⑤ keepAlive 60→45 秒（0x3C→0x2D，安卓同款）；⑥ `buildSUBSCRIBE` 加用户属性 authorization=tmelogin + pubsub=unicast（安卓同款）。Login 请求参数已与 smali `checkMusicAppQr` 再核对过（musicid Number、qrCodeID String、token String、comm 覆写 tmeLoginType），与 iOS 一致，不动。
- `JuheMusic-iOS/Services/LoginService.swift`（qqLoginFlow）：① 新增 `musicQRFailReason`，取码（请求构造/无 HTTP 响应/HTTP 非 2xx/解析失败）与 MQTT（连接被拒/服务器重定向/订阅失败/异常）各步都记具体原因；② 兜底文案改成“QQ 音乐码获取失败（原因），已显示 QQ 扫码（旧）”，不再静默回落；③ 新增 `qqCreateResponseSummary`（只取顶层 code/ret，不打几十 KB 的 base64 码图）；④ 失败原因先取到 `let failReason` 再进 MainActor 闭包，不直接捕获可变局部 var。
- 网易登录未动。
## Step 5 — 版本号（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：两处 “iOS 版 v13” → “iOS 版 v14”（顶部版本号行 + 关于文案，关于文案同步写了 v14 改动）。全工程再无 “iOS 版 v13”字串。

## 未验证清单（等真机）
1. 播放条位置：点推荐歌后，播放条应在导航栏上方、导航栏贴底可点，且两者不再重叠。
2. 闪退：反复点“重试”/退出重开扫码界面、登录成功瞬间播歌/下载，不应再闪退（SessionStore 竞态是静态审计的确定根因，崩溃日志仍可最终确认）。
3. QQ 音乐码：扫码页应先出 QQ 音乐码，用 QQ 音乐扫应进确认页不再跳下载；若仍失败，状态文案会写明具体原因（取码 HTTP 码/解析失败/MQTT 原因）。
4. QQ 搜索：QQ 音源下搜索应能出结果，不再报“无法构造请求地址”。
5. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v14 无关，未动）。
