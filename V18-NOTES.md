# iOS v18 NOTES

## 目标
修用户 2026-11-27 23:50 在 v17 上报的问题（iPhone 17 Pro Max，iOS 27.3）：QQ 音乐扫码确认后卡在“已扫码，等待在手机上点确认…”——用户已在 QQ 音乐里点了确认，App 既不登录也不报错，一直卡到 5 分钟二维码超时。只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v18”。

## Step 0 — smali 证据核实（父代理已定位，本步复核确认）

### 证据文件
`~/workspace/apk-work/juhe-fix/juhe-decoded/smali_classes4/io/github/currencortex/music/data/qqmusic/QqMusicQrSubscription$connect$1.smali`，`messageArrived` 方法（第 129–375 行）。

### 安卓行为（已复核）
- 收到 PUBLISH 后先校验 topic 等于订阅的 `management.qrcode_login/<qrcodeID>`，否则忽略。
- 取 `message.getProperties()` → `getUserProperties()`，遍历找 key == `"type"` 的用户属性（User Property），按其 **value** 分流：
  - `"scanned"` → `Event.Scanned`（已扫码）
  - `"cookies"` → `parseAuthorization(payload)`：payload 解析为 `{"cookies": {"qqmusic_uin": ..., "qqmusic_key": ...}}`
  - `"loginFailed"` → `Event.Failed`，文案就是 `"QQ音乐扫码授权失败"`
  - `"canceled"` → `Event.Cancelled`
  - `"timeout"` → `Event.Expired`
- 没有 `"type"` 用户属性的报文**整条忽略**（不发任何事件）。

### iOS v17 的 bug（与用户截图一致）
- `parsePUBLISH` 把属性段整段跳过（`reader.bytes(propsLen)`），只返回 `(topic, payload)`。
- `run()` 的 PUBLISH 循环对每条报文都调 `parseAuthorizationPayload`：有 cookies 就返回授权，**否则无条件调 `onScanned()`**。
- 所以 `"loginFailed"` / `"canceled"` / `"timeout"` 推送都被误读成“已扫码”，App 卡在“已扫码”直到 5 分钟超时——正是用户 23:50 截图的样子。
- v17 的闪退修复已确认有效（SUBACK / 已扫码 PUBLISH 都不再崩），ByteReader 不动。

## Step 1 — parsePUBLISH 解析 MQTT v5 属性段（已做）
- `JuheMusic-iOS/Services/QQMusicQRSubscription.swift`：
  - `parsePUBLISH` 现在返回 `(topic, payload, userProperties)`，userProperties 是属性段里的用户属性字典；payload 切片位置与原来完全一致（属性段仍由 `reader.bytes(propsLen)` 一次性取走，offset 推进量不变）。
  - 新增 `parseUserProperties(_:length:)`：在属性段里逐条走属性，0x26 用户属性读 UTF-8 键 + UTF-8 值进字典；其余属性按 OASIS MQTT 5.0 Table 2-4 的线长跳过（1 字节：0x01/0x17/0x19/0x24/0x25/0x28/0x29/0x2A；2 字节：0x13/0x21/0x22/0x23；4 字节：0x02/0x11/0x18/0x27；变长：0x0B；UTF-8：0x03/0x08/0x12/0x15/0x1A/0x1C/0x1F；二进制：0x09/0x16）。未知标识符或长度不足时返回已收集的，不丢整条报文。
  - 注意：任务里给的跳表与 OASIS 规范对不上（0x1F 出现两次、0x15 被写成 2 字节——但 0x15 是鉴权方式 UTF-8 字符串，buildCONNECT 本来就这么用且服务端接受），所以按 OASIS Table 2-4（docs.oasis-open.org，实测核对）实现；0x26 用户属性与 0x15 鉴权方式两处与现有代码和服务端行为一致。PUBLISH 按规范只能带 0x01/0x02/0x03/0x08/0x09/0x0B/0x26，其余分支为求稳妥。
- ByteReader 未动（v17 已确认修好）。

## Step 2 — run() 按 type 分流（已做）
- `run()` 的 PUBLISH 循环改成 `switch publish.userProperties["type"]`：
  - `"cookies"`：调 `parseAuthorizationPayload`，有授权就返回；解析失败**不调 onScanned()**，继续等。
  - `"scanned"`：调 `onScanned()`。
  - `"loginFailed"`：抛新增的 `SubscriptionError.authorizationFailed`。
  - `"canceled"` / `"timeout"`：抛现有的 `SubscriptionError.timedOut`（走换码流程）。
  - 无 type（nil 或其他值）：`continue`，整条忽略（安卓同款）。
- `SubscriptionError` 新增 `authorizationFailed` case；`waitForAuthorization` 的注释同步改成“onScanned 只在 type=scanned 时回调”。MQTT 握手/重试、5 分钟超时、NetEase 登录均未动。
## Step 3 — LoginService 处理 authorizationFailed（已做）
- `JuheMusic-iOS/Services/LoginService.swift`（qqLoginFlow 的 SubscriptionError switch，新增 case，与 connectFailed/subscribeFailed 同一模式）：
  - `.authorizationFailed`：`musicQRFailReason = "QQ音乐扫码授权失败"`，`musicQRFailedEarly = true` → 回落 ptlogin，状态文案显示原因（走现有 `musicQRFailedEarly` 分支）。
- 超时/断开处理未动（`continue` → 换新码），5 分钟超时未动。

## Step 4 — 版本号 v18（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：两处 “iOS 版 v17” → “iOS 版 v18”（顶部版本号行 + 关于文案，关于文案同步写了 v18 改动）。其余 v17 内容未动。
- 自查：parsePUBLISH 唯一调用方是 run()（已改）；LoginService 的 switch 已覆盖全部 7 个 SubscriptionError case；ByteReader 未动（3 处 startIndex 相对下标仍在）；搜索“取消”按钮未动；网易登录未动。

## 未验证清单（等真机）
1. 扫码 → QQ 音乐里点确认 → 应登录成功进首页（不再卡“已扫码”）。
2. 若 QQ 拒绝确认，应显示“QQ音乐扫码授权失败”并回落 ptlogin 码，而不是卡到超时。
3. 取消/超时推送应换一张新码（现有 .timedOut 流程）。
4. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v18 无关，未动）。
