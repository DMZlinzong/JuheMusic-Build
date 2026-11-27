# iOS v15 NOTES

## 目标
修用户 2026-11-27 22:17 在 v14 上报的两个问题（iPhone 17 Pro Max，iOS 27.3，附截图 + 录屏），另加用户 22:20 追加的样式要求（迷你播放条与导航栏做成系统同款液态玻璃）。
- ① 导航栏错位了：v14 的 `.toolbar(.hidden, for: .tabBar)` 只藏了 tab 项，没藏住悬浮胶囊背景，屏幕中部漂着一个空胶囊，底部自定义 tab 行还在，等于两个导航栏。
- ② 还是闪退：录屏显示打开 QQ 扫码登录界面、码出来后不久就闪退回桌面，崩在 MQTT 订阅/重试那段。
- ③（新增）液态玻璃：迷你播放条与自定义导航栏做成系统同款 Liquid Glass（iOS 26/27 玻璃：半透明、可折射、透过能看到内容，像系统悬浮导航栏与控制中心）。
只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v15”。

## Step 0 — 证据核实（截图 + 录屏逐帧）

### Bug 1 幽灵胶囊（已确认）
- 用户截图（下载页 22:10）与录屏第 4 秒帧（首页带搜索栏）：屏幕中下部漂着一个空的深色胶囊（胶囊里还有一个更暗的椭圆），在迷你播放条上方；底部自定义 tab 行（首页/下载/设置）正常在最底。胶囊位置正好是 TabView 的底部边缘——TabView 在 VStack 里被 MiniPlayerBar + 自定义 tab 行顶短了，悬浮 tab bar 的背景胶囊就浮在屏幕中部。
- 结论：`.toolbar(.hidden, for: .tabBar)` 在 iOS 27.3 上只藏 tab 项（图标/文字），藏不掉悬浮胶囊的背景容器。v11/v13/v14 三次都败在系统 tab bar 上，这次不再试另一个隐藏 API，直接不用系统 TabView。

### Bug 2 闪退时序（录屏逐帧确认）
- 录屏 7.87 秒，逐帧：首页 → 下载页 → 首页（推荐）→ 首页（搜索栏）→ 设置页（iOS 版 v14）→ 扫码登录页（QQ 音乐码已出，状态“用 QQ 音乐 App 扫码登录（等待扫码，过期自动换一张）…”）→ 约 0.75 秒后切回 iPhone 主屏幕（App 资源库）= 应用闪退。
- 所以崩在 QQ 音乐码显示出来之后、MQTT 等待授权那段（CONNACK 0x9D 重试 3 次、或 3 次失败后兜底 ptlogin 的过渡期）。不是点扫码就闪（v11/v12 那个），也不是重试/重开时闪（v12/v13 那个），是码出来后等授权时闪。

### Bug 2 静态审计（MQTT 重试路径，未找到确定崩溃点）
逐段核查 `QQMusicQRSubscription.swift`（v14）+ `LoginService.swift` 的 qqLoginFlow：
- `connackReason`：ByteReader 跳变长 Remaining Length 后取原因字节，全程 `byte()` 判空，无越界。
- `extractPacket` / `parsePUBLISH` / `isSubackSuccess` / `parseAuthorizationPayload`：全部长度 guard，`Data[range]` 上下界都经校验；`ByteReader.varInt` 最多 4 字节；`appendVarInt`/`appendUTF8` 只处理短串，无溢出。
- `waitForAuthorization` 重试循环：3 次尝试串行（await），每次 `waitForAuthorizationOnce` 建一条新 WebSocket，旧 socket 由 defer 关掉；`useAnotherServer`/`serverMoved` 才继续，其他错误（含取消）直接抛；`lastError` 只在循环走完后抛。
- `waitForAuthorizationOnce`：`withTaskCancellationHandler` + `withThrowingTaskGroup`（run 任务 + 300 秒超时任务），`group.next()` 取首个结果，`group.cancelAll()` 后返回；取消时 onCancel 关 socket。`run` 的 pingTask 是 unstructured Task，`defer { pingTask.cancel() }` 只发取消信号不等它停下——但 pingTask 只在 SUBSCRIBE 成功后才创建，0x9D 路径到不了 SUBSCRIBE，本次崩溃与它无关（仍列为加固项，见 Step 2）。
- `qqLoginFlow`：状态更新全在 `MainActor.run` / `Task { @MainActor }`；`musicQRFailReason` 先取 `let failReason` 再进闭包（v14 已修）；取消时 `if Task.isCancelled { return }` 检查点齐全；`startLogin` 新任务先 `await previous?.value` 等旧任务停下。
- 全工程无 `as!`/`try!`；`cookieJar`（v13 NSLock）与 `SessionStore.sessions`（v14 MainActor）已修。
- 结论：**静态审计没有找到一个能确定复现的 trap**。最可疑的仍是 v14 新增的 MQTT 快速重试本身：3 次尝试在 1 秒内连续建/关 WebSocket（每次握手 + CONNECT + CONNACK），旧 socket 的底层连接未必完全拆掉，新 socket 就建起来了；`withTaskCancellationHandler` + 任务组 + 重试循环的组合在取消/失败交错时也未经真机验证。按任务要求做防御性加固（Step 2），**不宣称已定位根因；若 v15 仍闪，需拿崩溃日志再查**。

### 样式：部署目标 iOS 17.0，玻璃必须守卫
- `JuheMusic-iOS.xcodeproj/project.pbxproj`：`IPHONEOS_DEPLOYMENT_TARGET = 17.0`（四处一致），`SWIFT_VERSION = 5.0`。`.glassEffect()` 是 iOS 26+ API，**必须 `if #available(iOS 26, *)` 守卫，低版本回退 `.ultraThinMaterial`**，否则低版本编不过。用户在 iOS 27.3 上，会看到玻璃效果。

## Step 1 — Bug 1 去掉系统 TabView，改手动切换（已做）
- `JuheMusic-iOS/JuheMusicApp.swift`（ContentView）：删掉 `TabView(selection:)` 与 `.toolbar(.hidden, for: .tabBar)`。改成 `ZStack` 里三页常驻（HomeView / DownloadsView / SettingsView），只显示选中页，其余 `opacity 0` + `allowsHitTesting(false)` + `accessibilityHidden(true)`。三页的 NavigationStack 与滚动状态都在，切换不丢；三页的 `.task`/`.onAppear`（首页加载推荐、下载页 reload、设置页算缓存）都会在启动时各跑一次，都是便宜且幂等的活，无副作用。
- 底部仍是确定性 VStack 顺序：内容 → MiniPlayerBar → 自定义 tab 行。系统 tab bar 已不在层级里，**幽灵胶囊无从产生**；屏幕中部只剩内容；底部恰好一个 tab 行，贴底可点。
- 未验证：本机无 Xcode/真机，靠布局语义核对；等用户装 v15 确认屏幕中部无胶囊、底部只有一个导航栏。

## Step 2 — Bug 2 MQTT 重试加固（已做，根因未定位，见 Step 0）
- `JuheMusic-iOS/Services/QQMusicQRSubscription.swift`（`waitForAuthorization`）：
  - 每次重试前先判 `Task.isCancelled`，取消即抛 CancellationError，不再拿旧 `lastError` 顶替取消。
  - 第 2、3 次尝试前 `try await Task.sleep(300ms)`：等上一条 WebSocket 完全拆掉再建下一条，避免新旧 socket 重叠；取消时 sleep 直接抛 CancellationError，立即退出。
  - 循环走完后仍判一次 `Task.isCancelled` 再抛 `lastError`。
- `run()`：发 CONNECT 与 SUBSCRIBE 前各加 `try Task.checkCancellation()`，取消的任务不碰 socket。
- pingTask 未动结构（只在 SUBSCRIBE 成功后创建，0x9D 路径到不了；defer 取消仍在）。`qqLoginFlow` 未动（取消检查点与 MainActor 状态更新已齐全）。
- 未验证：本机无 Xcode/真机，无法复现崩溃；以上是防御性加固，不等于已定位根因。等用户装 v15 打开 QQ 扫码、等授权确认还闪不闪；若仍闪，需拿崩溃日志再查。

## Step 3 — 液态玻璃（已做）
- 新增 `View.liquidGlass(in:)`（`JuheMusic-iOS/JuheMusicApp.swift`，`@ViewBuilder` 扩展，全工程可见）：`if #available(iOS 26, *)` 时用 `.glassEffect(.regular, in: shape)`，低版本回退 `.background(.ultraThinMaterial)`。部署目标 iOS 17.0，守卫是必需的。
- `MiniPlayerBar`（`JuheMusic-iOS/Views/PlayerView.swift`）：`.background(.ultraThinMaterial)` 改成 `.liquidGlass(in: RoundedRectangle(cornerRadius: 16))`，并加 `.padding(.horizontal, 12)` + `.padding(.bottom, 8)`，浮成一张玻璃卡片（无歌时仍是 EmptyView 零高度，padding 在 `if let` 分支内，不占地方）。
- 自定义 tab 行（`JuheMusicApp.swift` `customTabBar`）：`.background(.ultraThinMaterial)` 改成 `.liquidGlass(in: Capsule())`，并加 `.padding(.horizontal, 16)` + `.padding(.bottom, 8)`，浮成系统同款玻璃胶囊（与系统悬浮导航栏同形），贴底可点。
- 未验证：本机无 Xcode/真机，靠 API 语义核对；等用户装 v15 看播放条与导航栏是不是玻璃质感（半透明、透过能看到内容）。

## Step 4 — 版本号（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：两处 “iOS 版 v14” → “iOS 版 v15”（顶部版本号行 + 关于文案，关于文案同步写了 v15 改动）。其余 v14 内容（网易安卓-header 主路 + EAPI 兜底、QQ ptlogin 兜底、MQTT 0x9C/0x9D 重试）未动。网易登录未动。

## 未验证清单（等真机）
1. 导航栏：屏幕中部应无胶囊，底部只有一个导航栏（玻璃胶囊，贴底可点）；切 tab 时各页状态不丢。
2. 闪退：打开 QQ 扫码、码出来后等授权，不应再闪退（加固未定位根因，崩溃日志仍可最终确认）。
3. 玻璃：播放条（圆角玻璃卡片）与导航栏（玻璃胶囊）应是半透明液态玻璃，透过能看到内容。
4. QQ 音乐码：扫码页应先出 QQ 音乐码（v14 的 MQTT 重试未动），用 QQ 音乐扫应进确认页；若仍兜底 ptlogin，状态文案会明说原因。
5. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v15 无关，未动）。
