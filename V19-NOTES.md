# iOS v19 NOTES

## 目标
v18 真机仍卡：用户 2026-11-28 07:03 截图——QQ 音乐扫码后 type=scanned 推送已正确收到（“已扫码”只在 type=scanned 时才显示，说明 v18 分流生效），但在 QQ 音乐里点确认后毫无进展：不登录、不报“授权失败”、不换码。父代理已核实安卓 smali 的 SUBSCRIBE（QoS 0 + 用户属性 authorization=tmelogin & pubsub=unicast，topic management.qrcode_login/<qrcodeID>）与 CONNECT 均与 iOS 一致，订阅方式不是差异。未知点有两个：① type=cookies 的 PUBLISH 到底有没有到达 iOS 客户端；② v18 的 parseUserProperties 跳表有错，cookies 报文的属性段里若 type 之前出现某个被错误分类/未收录的标识符，解析会提前 bail、返回残缺字典，type 被静默丢掉——报文看起来就像“无 type 被忽略”，与当前症状完全吻合。本版：修正跳表 + 加可见诊断（把每条推送的 type 与 payload 预览打到扫码页）+ 一处稳健性兜底。只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v19”。ByteReader（v17 已确认）、MQTT 握手/重试、网易登录、搜索“取消”按钮均不动。

## Step 1 — 修正 parseUserProperties 属性跳表（已做）
`JuheMusic-iOS/Services/QQMusicQRSubscription.swift` 的 `parseUserProperties` 改按任务给定的 OASIS MQTT 5.0 Table 2-4 线长：
- Byte（跳 1）：0x01, 0x17, 0x19, 0x22, 0x23, 0x25, 0x27, 0x28
- Two Byte Integer（跳 2）：0x13, 0x1F, 0x20, 0x21
- Four Byte Integer（跳 4）：0x02, 0x11, 0x18, 0x24
- Variable Byte Integer（跳 varint）：0x0B
- UTF-8 Encoded String（ByteReader.utf8() 跳）：0x03, 0x08, 0x12, 0x15, 0x1A, 0x1C, 0x1D
- Binary Data（变长长度 + bytes 跳）：0x09, 0x16
- UTF-8 String Pair：0x26（收进字典，不变）
- 未知标识符：停止解析属性段、返回已收集的字典，整条报文不失败（行为不变）。

v18 的错误条目（对照上表）：
- 0x1F 被列进 UTF-8 组——实际是 Two Byte Integer（Receive Maximum）。
- 0x24 被列进 1 字节组——实际是 Four Byte Integer（Maximum Packet Size）。
- 0x22 / 0x23 被列进 2 字节组——实际是 Byte（Maximum QoS / Retain Available）。
- 0x27 被列进 4 字节组——实际是 Byte（Subscription Identifier Available）。
- 0x1D（Reason String，UTF-8）整条缺失——遇到即落到 default 提前 bail。
- 0x20（Topic Alias Maximum，Two Byte Integer）整条缺失——同样提前 bail。
- 另：v18 的 1 字节组还含 0x29 / 0x2A（不在 Table 2-4 里，本版按给定表去掉）；0x13 在 v18 是 2 字节（对，保留）；0x21 在 v18 是 2 字节（对，保留）。
后果示例：cookies 报文属性段若依次带 0x1D Reason String 或 0x20 等标识符且排在 0x26 type 之前，v18 会在读到它们时直接返回残缺字典 → type 丢失 → run() 走 default 忽略 → 界面永远停在“已扫码”。本版修正后可完整走完属性段。

## Step 2 — onDebug 诊断通道（已做）
- `QQMusicQRSubscription.swift`：`waitForAuthorization` / `waitForAuthorizationOnce` / `run` 三层都新增可选参数 `onDebug: ((String) -> Void)? = nil`，逐层透传（默认值 nil，旧调用点不受影响）。
- `run()` 里 SUBSCRIBE 成功（SUBACK 校验通过）后先调一次 `onDebug?("已订阅，等待推送")`。
- PUBLISH 循环加每次 run() 独立的计数器 `publishCount`；每解析出一条 PUBLISH 就调 `onDebug?("推送#<n> type=<type 值或 无> 长度=<payload 字节数> <预览>")`，预览 = payload 按 UTF-8 有损解码后取前 80 个字符（`String(decoding:as:)` 本身即有损替换非法字节）。诊断发生在 type 分流之前，所以被忽略/被误分的报文也会留痕。
- 只打前 80 字、不打完整 payload；cookies JSON 的开头可能出现在预览里——这是本诊断版有意为之，内容只显示在用户自己手机的扫码页上，不落盘、不外发。

## Step 4 — 稳健性：完整 cookies payload 先于 type 分流认账（已做）
- `run()` 循环里、type switch 之前先调 `parseAuthorizationPayload(publish.payload)`：解析成功（payload 里带完整且合法的 qqmusic_uin + qqmusic_key）就直接返回 Authorization，不看 type 是什么。
- 这是**对安卓的刻意偏离**：安卓是先看 type、只有 type=cookies 才解析 payload。理由：携带完整合法 cookies 的 payload 只可能在真授权时到达，不存在误报场景；而 type 的解析链（属性段走表）正是 v18/v19 怀疑出错的一环——即使 type 仍被某个未预料的属性标识符丢掉，授权 payload 本身完整时也能登录成功，不再卡死。
- type switch 保留原样，管辖 payload 不是授权时的 scanned / loginFailed / canceled / timeout / 无 type 处理；其中 "cookies" 分支现在只剩“type 说是 cookies 但 payload 不完整”一种情况，处理与 v18 一致（不当已扫码、继续等）。

## Step 3 — 诊断显示到扫码页（已做）
- `JuheMusic-iOS/Services/LoginService.swift`：
  - 新增 `@Published private(set) var qqDebugLog: String = ""`（与 qqShowingPtlogin 相邻）。
  - 新增私有方法 `appendQQDebugLine(_:)`：追加一行、只留最后 6 行、换行拼接；只在主线程调用。
  - `qqLoginFlow` 的 `waitForAuthorization` 调用改为显式标签闭包（原尾随闭包会绑到最后一个闭包参数，必须改）：`onScanned` 行为一字未动；新增 `onDebug` 闭包，切 MainActor 后调 `appendQQDebugLine`。
  - 登录行为、状态流转、超时、回落逻辑均未动。
- `JuheMusic-iOS/Views/QRLoginView.swift`：在 statusDetail 文案下方、sameDeviceNote 上方，`qqDebugLog` 非空时以 `.caption2.monospaced()` 小字等宽显示（多行居中）。qqDebugLog 只由 QQ 音乐扫码主路写入，网易/ptlogin 时为空、不显示。

## Step 5 — 版本号 v19（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：顶部版本号 “iOS 版 v18” → “iOS 版 v19”；关于文案同步改 v19（开头补了 v19 三项改动：推送诊断上屏、属性跳表修正、cookies payload 直接认账；其余沿用 v18 文案）。

## 自查
- parseUserProperties 跳表与任务给定 Table 2-4 逐项对过；ByteReader 未动（startIndex 相对下标 3 处仍在）；MQTT 握手/重试、SUBSCRIBE 内容、5 分钟超时未动；网易登录未动；搜索“取消”按钮未动。
- waitForAuthorization 全工程唯一调用方是 qqLoginFlow（已传 onDebug）；onDebug 默认 nil，其余潜在调用不受影响。
- LoginService 的 SubscriptionError switch 未新增/删除 case，不受影响。

## 未验证清单（等真机）
1. 打开 QQ 音乐扫码：码出来后扫码页状态文案下方应出现小字诊断行——先是“已订阅，等待推送”，扫码后出现“推送#1 type=scanned …”。
2. 在 QQ 音乐里点确认后**截一张扫码页的图**发回来：诊断行会直接写明服务端发了什么——
   - 出现“推送#2 type=cookies 长度=… {\"cookies\":…”且随后登录成功 → 根因就是 v18 跳表丢 type，已修。
   - 出现“推送#2 type=cookies”但仍没登录 → 看 payload 预览与长度，cookies 可能不完整，另查 parseAuthorizationPayload / Login 换会话。
   - 点确认后**没有任何新的推送#行** → cookies 推送根本没到 iOS 客户端（服务端/订阅侧问题），下一步查订阅与服务端行为，不是解析问题。
   - 出现 type=loginFailed → App 应显示“QQ音乐扫码授权失败”并回落 ptlogin 码（v18 已有行为）。
3. 若靠 Step 4 兜底登录成功（推送行 type 不是 cookies、但 payload 预览以 {"cookies" 开头），也请把截图发回——能反证 type 确实被丢过。
4. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v19 无关，未动）。
