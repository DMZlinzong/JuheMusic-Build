# iOS v16 NOTES

## 目标
修用户 2026-11-27 23:01 在 v15 上报的两个问题（iPhone 17 Pro Max，iOS 27.3，附截图）。
- ① 搜索栏位置错了：首页的搜索栏（“搜索歌曲、歌手”）在屏幕底部、迷你播放条上方；用户要它回顶部，底部只留播放卡片 + 导航栏。
- ② 还是闪退：v15 的 MQTT 加固没修好闪退，崩溃点不在（只在）MQTT 重试那段，本次做全 App 加宽审计。
只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v16”。

## Step 0 — 证据核实（截图 + 全 App 审计）

### Bug 1 搜索栏位置（截图已确认）
- 用户截图（首页 23:01）：中部已无胶囊（v15 导航栏修法有效），底部只有一个玻璃胶囊导航栏、其上是玻璃播放卡片；但搜索栏“搜索歌曲、歌手”在首页内容区最底部、播放卡片上方。根因：HomeView 用系统 `.searchable(text:prompt:)` 挂在 NavigationStack 上，iOS 26/27 的悬浮导航 UI 把这个搜索框渲染到底部。修法：去掉 `.searchable`，在首页内容区顶部放一个自定义 TextField（放大镜图标 + 同样提示文案，绑同一个 viewModel.keyword），位置完全由 VStack 顺序决定。

### Bug 2 全 App 审计（v15 加固未修好 → 审计范围扩大到全 App）
逐文件核查（本机无 Xcode/真机，静态审计）：
- 全工程无 `as!` / `try!`；全工程只剩 3 处 `!`，全是 `urls(for:in:).first!`（QueueStore applicationSupport、PlaybackCache caches、DownloadService documents）与字面量合法 URL 的 `URL(string:)!`——标准目录在 iOS 上恒有值，不是崩溃点。
- 所有数组下标都有 guard：QueueSnapshot.currentSong（indices.contains）、playQueue/next/previous（indices.contains / 空队列 guard）、LyricLine 二分查找（low <= high，mid 恒在界内）、LyricsService 的 Range 转换（guard）、LoginService 的 kv[0]（kv.count >= 2 之后）。
- 所有 @Published 写都在 MainActor 或已派到 MainActor：HomeViewModel（@MainActor）、RecommendationsService.load（MainActor.run）、DownloadService.setState（@MainActor）、LoginService 状态更新（MainActor.run / Task { @MainActor }）、SessionStore.save/clear 的写（v14 已改走 MainActor）。
- MQTT（QQMusicQRSubscription）：v14/v15 两轮审计已确认 connackReason/ByteReader/parsePUBLISH/parseAuthorizationPayload 全程判空、无越界；v15 的 300ms sleep 与取消检查点齐全，无新引入的边角。
- PlaybackService：KVO/通知/timeObserver 全是 [weak self] + MainActor 跳转；next/previous 空队列 guard；restoreFromSnapshotIfNeeded 单次 guard；无问题。
- QueueStore：pendingSnapshot/saveWorkItem 全在 workQueue 串行；flush/clear 用 workQueue.sync，无死锁路径（write 不回调 flush）。
- DownloadService：runningTasks 有 NSLock；FileDownloader 的 continuation 只 resume 一次（didFinishDownloadingTo 成功后 didCompleteWithError 的 error 为 nil 不二次 resume）。
- LyricsService/MusicSourceAPI/解析：全部 try?/guard/compactMap 容错，无强制解包。
- 结论：**静态审计仍未找到一个能确定复现的 trap**。

### Bug 2 审计中发现的一个真实竞态（SessionStore 的读从未加锁）
- v13 修了 cookieJar 的并发读写，v14 修了 `SessionStore.sessions` 的**写**（save/clear 走 MainActor）——但 `sessions` 的**读**从未保护过：
  - 写：`LoginService.qqSaveSession`（LoginService.swift:356）与 `neteaseFinishLogin`（:992）在登录任务（协作池后台线程）里调 `sessionStore.save`，写发生在 MainActor 上。
  - 读：`DownloadService.taskKey`（DownloadService.swift:85）与 `runDownload`（:131）在下载任务（非 MainActor 的 Task）里调 `sessionStore.session(for:)`，直接读 `sessions` 字典。
  - 下载进行中恰好登录成功 → 后台线程读字典的同时主线程写字典 = Swift Dictionary 数据竞态（与 v13 cookieJar、v14 sessions 写同类 EXC_BAD_ACCESS）。v14 只修了写，没修读，这条路一直漏着。
- 是否就是本次闪退的根因：**无法确定**（用户没说 v15 是在哪一步闪的，可能是登录时、也可能是播歌/下载时；且该竞态需要“下载进行中 + 登录完成”同时发生，窗口窄）。但它是本次审计发现的唯一一个真实的、未修过的同类竞态，值得修；其余两处加固（去 `.searchable`、拆 MiniPlayerBar 嵌套 Button）见 Step 2。

### Bug 2 其他嫌疑点（未定位，列出不修或随 Bug 1 一并去掉）
- `.searchable`（iOS 26/27 新悬浮搜索 UI）：三个 NavigationStack 常驻 ZStack（两个 opacity 0 隐藏）+ 系统搜索框，是全 App 里唯一一块 iOS 26/27 新系统 UI 与隐藏视图层叠的组合；本次 Bug 1 把它整个去掉，嫌疑随之消除。
- v15 ZStack 三页常驻：各页 `.task`（首页加载推荐、下载页 reload、设置页算缓存）启动时各跑一次，都是便宜幂等的活；无共享可变状态，无竞态，不动。
- `liquidGlass` / `.glassEffect`：iOS 26+ API，`#available` 守卫齐全；系统 API 本身出问题无法从 App 侧修，不动。
- MiniPlayerBar 嵌套 Button（外层 Button 包内层播放/暂停 Button）：SwiftUI 嵌套按钮属未定义行为（内层不一定响应），虽无已知崩溃报告，但结构本身不规范，随本次一并拆掉（见 Step 2）。

## Step 1 — Bug 1 搜索栏改回顶部（已做）
- `JuheMusic-iOS/Views/HomeView.swift`：
  - 删掉 NavigationStack 上的 `.searchable(text:prompt:)`（系统在 iOS 26/27 上把它渲染到底部，且与隐藏的 NavigationStack 层叠）。
  - 在 `content` 的 ScrollView → VStack 里，第一个元素放自定义 `searchField`：放大镜图标 + `TextField("搜索歌曲、歌手", text: $viewModel.keyword)`（`textInputAutocapitalization(.never)`、`autocorrectionDisabled()`、`submitLabel(.search)`），圆角灰底，与原搜索框同形；关键字非空时右侧出现 × 清除按钮（点按清空，等价于系统搜索框的清除）。
  - 顺序定死：标题（navigationTitle）→ 搜索框 → 音源切换 → 推荐/搜索结果；底部只有迷你播放条 + 一个导航栏。
  - ScrollView 加 `.scrollDismissesKeyboard(.interactively)`（下滑收键盘，补系统搜索框的手势）。
  - 其余不动：`.onChange(of: viewModel.keyword)` → `viewModel.searchKeywordChanged()`（400ms 防抖）保留；关键字非空显示 searchResultsSection、为空显示 recommendationsSection 的切换保留；推荐点按填关键词后触发搜索的逻辑保留。
- 未验证：本机无 Xcode/真机，靠布局语义核对；等用户装 v16 确认搜索栏在顶部、底部只有播放卡片 + 导航栏。

## Step 2 — Bug 2 加固（根因未定位，见 Step 0）
- `JuheMusic-iOS/Services/SessionStore.swift`（本次审计的唯一真实竞态，修读侧）：
  - 新增 `NSLock`（`sessionsLock`）；`session(for:)` 与 `isLoggedIn(_:)` 的读加锁；`save`/`clear` 的字典写同样在锁内（save/clear 仍先走 MainActor 派发，保证 @Published 通知在主线程，锁只串行化字典本身的访问，不改变通知线程）。
  - 调用点签名全不动（DownloadService/PlaybackService/SettingsView/LoginService 都不用改）。
  - 锁无嵌套、无重入：每个方法只在自己的字典访问处加锁，不互相调用持锁方法，无死锁路径。
- `JuheMusic-iOS/Views/PlayerView.swift`（MiniPlayerBar 嵌套 Button 拆掉）：
  - 外层 `Button { showPlayer = true }` 改成普通 HStack + `.onTapGesture { showPlayer = true }`；内层播放/暂停仍是独立 Button。点卡片开播放器、点暂停钮只切播放状态，互不干扰；不再有 Button 包 Button 的未定义结构。
- `.searchable` 已随 Bug 1 整个去掉（见 Step 1），iOS 26/27 悬浮搜索 UI 不再参与。
- 未验证：本机无 Xcode/真机；以上是防御性加固 + 一个真实竞态修复，**不等于已定位根因**。等用户装 v16 测还闪不闪；若仍闪，**必须拿 iOS 崩溃日志（设置 → 隐私与安全性 → 分析与改进 → 分析数据里找聚合音乐的 ips 文件）再查**，静态审计到此为止能找的都找过了。

## Step 3 — 版本号（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：两处 “iOS 版 v15” → “iOS 版 v16”（顶部版本号行 + 关于文案，关于文案同步写了 v16 改动）。其余 v15 内容（手动切换导航栏、液态玻璃、MQTT 0x9C/0x9D 重试、QQ ptlogin 兜底）未动。网易登录未动。

## 未验证清单（等真机）
1. 搜索栏：应在首页顶部（标题下方、音源切换上方），底部只有播放卡片 + 一个导航栏；输入关键词应正常出搜索结果（400ms 防抖）。
2. 闪退：打开 QQ 扫码等授权、播歌、下载、切 tab 时不应再闪退（加固未定位根因；若仍闪需拿崩溃日志再查）。
3. 播放条：点卡片开全屏播放器、点暂停钮只切播放/暂停，互不干扰。
4. QQ 音乐码：扫码页应先出 QQ 音乐码（v14/v15 的 MQTT 重试未动），用 QQ 音乐扫应进确认页；若仍兜底 ptlogin，状态文案会明说原因。
5. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v16 无关，未动）。
