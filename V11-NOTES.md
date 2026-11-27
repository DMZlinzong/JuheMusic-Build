# iOS v11 NOTES

## 目标
- ① QQ：加 QQ 音乐 App 扫码登录（安卓原版 createMusicAppQr 流程），iOS 现在只有 ptlogin 码（QQ 码），实测 QQ 音乐扫了跳 QQ 安卓下载、QQ 扫了确认后报“登录暂时不可用”。
- ② 网易：把 iOS 的 EAPI（桌面端）换成安卓的官方手机端登录（music.163.com /api/login/qrcode/unikey + /api/login/qrcode/client/login，带安卓手机客户端身份），解决 -462。
- 不推 GitHub、不跑 CI，只改代码 + 写笔记；父代理负责推送与构建。版本号统一改成“iOS 版 v11”。

## Step 1 — QQ 逆向结果（安卓原版，车机版 v12 smali）
源：`~/workspace/apk-work/juhe-car/v12/decoded/smali_classes4/io/github/currencortex/music/data/qqmusic/QqDirectMusicClient.smali`（createMusicAppQr ~13147、checkMusicAppQr ~10196、qrStatus ~24597、cgi ~7506、common ~12924）与 `QqMusicQrSubscription.smali`。

### CreateQRCode（取 QQ 音乐码）
- POST `https://u.y.qq.com/cgi-bin/musicu.fcg`（裸 URL，无 query 参数），头：`User-Agent: QQMusic 2005000982(android 15) (Phone)`（与 iOS 现有 `QQDevice.userAgent` 一致）、`Referer: https://y.qq.com/`、`Content-Type: application/json`，无 Cookie（未登录）。
- 请求体：`{"comm": {...}, "music.login.LoginServer.CreateQRCode": {"module": "music.login.LoginServer", "method": "CreateQRCode", "param": {...}}}`（键名是 module + "." + method；iOS 现有代码用 `req_0` 作键名同样会被接受，响应按同键名回包，本实现沿用 `req_0`）。
- param：`{"tmeAppID": "qqmusic", "ct": 11, "cv": 7658, "v": 7658}`。
- comm（common 默认值 + override `{ct: 23, cv: 0}` 合并，override 优先）：`{"ct": 23, "cv": 0, "v": 7658, "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614", "tmeAppID": "qqmusic", "format": "json", "inCharset": "utf-8", "outCharset": "utf-8", "uid": "0"}`。
- 响应（`req_0.data` 内）：`qrcodeID`（非空、且不含 `/`、`+`、`#` 字符，否则安卓抛解析错）；`qrcode` 是 `data:image/png;base64,...`，逗号后的部分 Base64 解码即二维码 PNG 字节——**服务端直接返回码图，iOS 不用自己编码 qrcodeID**。
- 响应码：`req_0.code == 0` 为成功（其余按现有 musicu.fcg 错误处理）。

### 状态通道：MQTT v5 over WebSocket（不是 HTTP 轮询）
- smali 里没有任何 QueryQRCode/CheckQRCode 之类的 HTTP 状态接口，唯一的状态通道是 MQTT 订阅。
- 连接：`wss://mu.y.qq.com:443/ws/handshake`，clientId = topic = `"management.qrcode_login/" + qrcodeID`。
- WS 头：`Origin: https://y.qq.com`、`Referer: https://y.qq.com/`、`User-Agent: Mozilla/5.0`；MQTT 认证方式 `pass`（无用户名/密码）。
- CONNECT 用户属性（User Property，MQTT v5）：`tmeAppID=qqmusic`、`business=management`、`hashTag=<qrcodeID>`、`clientTag=management.user`、`userID=<qrcodeID>`。
- 订阅 topic `management.qrcode_login/<qrcodeID>`；服务端推送的 Authorized 消息 payload 是 JSON：`{"cookies": {"qqmusic_uin": "<uin>", "qqmusic_key": "<key>", ...}}` → musicId = qqmusic_uin（Long）、token = qqmusic_key。
- 其余事件：Waiting（待扫）、Scanned（已扫待确认）、Expired（过期）、Cancelled、Failed；推送断开时安卓提示“QQ 音乐扫码远程推送已断开，请重新获取二维码”。

### Login（确认后换会话）
- POST musicu.fcg，module `music.login.LoginServer`，method `Login`。
- param：`{"musicid": <musicId 数字>, "qrCodeID": "<qrcodeID>", "token": "<qqmusic_key>"}`。
- comm：common 默认值 + override `{tmeLoginType: 6}` → `{"ct": 11, "cv": 7658, "v": 7658, "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614", "tmeAppID": "qqmusic", "format": "json", "inCharset": "utf-8", "outCharset": "utf-8", "uid": "0", "tmeLoginType": 6}`，无 Cookie。
- 响应经 finishLogin 解析成 DirectCredential（会话 + profile）；iOS 侧对应走现有 `qqSaveSession`（cookie 形态与扫码登录同格式，见 LoginService.swift）。

### iOS 实现风险（实话）
- iOS 工程没有任何 SPM 依赖；为保持改动最小，不引 CocoaMQTT，改为手写最小 MQTT v5 客户端（URLSessionWebSocketTask + 报文组装/解析，单文件 `QQMusicQRSubscription.swift`：CONNECT 带上述用户属性、SUBSCRIBE、PING 保活、PUBLISH 解析、超时 5 分钟）。
- 手写 MQTT 无法在本机编译验证（无 Xcode），也未经真机验证——这是 v11 风险最高的一块；CreateQRCode / Login 两个 HTTP 部分是按 smali 原样移植的，风险较低。
- 若 MQTT 连不上/被拒，QQ 音乐扫码会停在“等待扫码”；ptlogin 码作为兜底保留（虽然目前被拒）。

## Step 2 — 网易逆向结果（安卓原版，车机版 v12 smali）
源：`~/workspace/apk-work/juhe-car/v12/decoded/smali_classes4/io/github/currencortex/music/core/netease/NeteaseGateway.smali`（unikey ~4306、client/login ~3114、official ~6359、official$default ~7176）与 `NeteaseTransport$request$3.smali`（请求组装）、`NeteaseClientProfile.smali`、`NeteaseEncoding.smali`。

### 重要纠正：安卓扫码登录走的也是 DESKTOP + EAPI，不是手机端协议
- 经 `official$default` 掩码逐位核对：unikey 调用的 mask `0x74`（bit 0x40 置位 → profile 取默认值 DESKTOP；其余 bool 均为 false）；client/login 直接调 transport，mask `0xd4`（bit 0x04 → encoding 取默认值 DESKTOP，bit 0x40 → profile 取默认值 DESKTOP）。`official` 的编码选择（LOG/WEB/DESKTOP）在这两个调用里都落到 DESKTOP。
- 因此安卓扫码登录 = POST `https://interfacepc.music.163.com/eapi/login/qrcode/unikey` 与 `/eapi/login/qrcode/client/login`，EAPI 密文（AES-ECB key `e82ckenh8dichen8`、digest `MD5("nobody"+path+"use"+json+"md5forencrypt")`），与 iOS v8 同款协议。**iOS v3 试过的明文官方接口（music.163.com/api/...）不是安卓用的路**；任务简报里“安卓走官方手机端”的说法不成立，实际差别在请求细节，不在协议。
- deviceId 也是 `UUID.randomUUID()`，与 iOS 同格式，不是差别。

### 安卓与 iOS v8 的唯一实质差别：EAPI header 里多了业务参数
- 安卓 EAPI header（DESKTOP）：`{os: "pc", appver: "3.1.17.204416", osver: "Microsoft-Windows-10-Professional-build-19045-64bit", deviceId, channel: "netease", __remember_me: "true", __csrf: "", requestId: "<毫秒>_<随机>"}`。`mobilename: "CurrentMusicX"` 与 `mode` 只出现在 PLAYBACK profile 的 header 里，扫码登录（DESKTOP）没有——iOS 不用加。
- 安卓 unikey 明文 body：`{type: 3, e_r: false, header: {...}}`；client/login 明文 body：`{key: "<unikey>", type: "3", e_r: false, header: {...}}`。header 里**不含** type/key。
- iOS v8 的 `NeteaseEAPI.params` 把 `headerBusiness`（unikey 的 `type: "3"`、client/login 的 `key` + `type: "3"`）也塞进了 header。**这就是安卓与 iOS 请求的唯一差别**，也是 v11 网易改动的核心：新主路用安卓同款 header（不含业务参数），旧 EAPI（header 含业务参数）保留作兜底。
- 其余均一致：UA 桌面 Chrome、Referer `https://music.163.com/`、Accept `application/json`、Cookie 罐、requestId 格式、二维码内容 `https://music.163.com/login?codekey=<unikey>`、轮询码 800/801/802/803、803 后 `acceptLogin` 收会话（Set-Cookie + 响应体 `cookie` 串 + profile）。
- 诚实说明：-462 是服务端风控裁决，header 对齐是目前能从 smali 核实到的唯一差异，**不能保证一定修好 -462**；且网易限流到 **2026-11-28 12:30 CST** 才能测，新路径记为**未测试**，不要声称已修好。

## Step 3 — iOS 实现（已完成，2026-11-27 晚）

### 改了哪些文件
- `JuheMusic-iOS/Services/LoginService.swift`：QQ 音乐扫码主路（新 `qqLoginFlow`）+ ptlogin 兜底（旧 `qqLoginFlow` 改名 `qqPtloginFlow`）+ `startQQPtloginLogin()` 入口 + `qqMusicQRLogin()` 换会话；网易主路/兜底拆成 `neteaseLoginFlow()`（wrapper）+ `neteaseLoginRun(useAndroidHeader:)`。
- `JuheMusic-iOS/Services/MusicSourceAPI.swift`（`SourceEndpoints`）：新增 `qqMusicQRCreateRequest()`、`qqMusicQRLoginRequest(musicId:qrCodeID:token:)`、`qqLoginComm(tmeLoginType:)`、`qqLoginMusicRequest(body:)`。
- `JuheMusic-iOS/Services/QQMusicQRSubscription.swift`（新增）：最小 MQTT v5 客户端。
- `JuheMusic-iOS/Views/QRLoginView.swift`：QQ 扫码页文案改为“QQ 音乐 App 的码”+ 新增“换用 QQ 扫码（旧）”按钮（waitingForScan/failed/expired 时显示）；QQ SDK 提示里的 open.qq.com 改为 connect.qq.com（之前写错了，正确的是 QQ 互联）。
- `JuheMusic-iOS/Views/SettingsView.swift`：版本字串 v10 → **v11**（第 20 行与第 88 行）；第 26 行车机版计数 v5 → v12（顺手修正的旧注释）。

### QQ 音乐扫码（主路）——精确请求
- CreateQRCode：POST `https://u.y.qq.com/cgi-bin/musicu.fcg`（裸 URL，无 query），头 `Content-Type: application/json`、`Referer: https://y.qq.com/`、`User-Agent: QQDevice.userAgent`，**不带 Cookie**；body `{"comm": {ct: 23, cv: 0, v: 7658, QIMEI36: "6c9d3cd110abca9b16311cee10001e717614", tmeAppID: "qqmusic", format: "json", inCharset: "utf-8", outCharset: "utf-8", uid: "0"}, "req_0": {"module": "music.login.LoginServer", "method": "CreateQRCode", "param": {"tmeAppID": "qqmusic", "ct": 11, "cv": 7658, "v": 7658}}}`。
- 响应：`req_0.code == 0`，`req_0.data.qrcodeID`（非空、不含 `/` `+` `#`）与 `req_0.data.qrcode`（`data:image/png;base64,...`，逗号后解码即码图）。**服务端直接返码图，iOS 不自己编码 qrcodeID**（见 Step 1）。
- 状态推送：MQTT v5 over WebSocket（`wss://mu.y.qq.com:443/ws/handshake`），见 `QQMusicQRSubscription.swift`（CONNECT 带用户属性、SUBSCRIBE、PING 30 秒保活、PUBLISH 解析、单张码 5 分钟超时）。
- Authorized 推送：`{"cookies": {"qqmusic_uin": "<uin>", "qqmusic_key": "<key>"}}` → musicId=uin、token=qqmusic_key。
- Login：POST 同一 musicu.fcg，body `{"comm": {…登录 comm… + tmeLoginType: 6}, "req_0": {"module": "music.login.LoginServer", "method": "Login", "param": {"musicid": <uin>, "qrCodeID": "<qrcodeID>", "token": "<key>"}}}`；响应 `req_0.data` 即 DirectCredential 字段，按安卓 `qqAuthCookieHeader` 同款拼进 cookieJar（`uin`/`qqmusic_uin`/`qm_keyst`/`qqmusic_key`/`login_type`/`psrf_qqopenid`/`psrf_qqrefresh_token`），再走现有 `qqSaveSession` 存会话（成功时 state 变 .success）。
- 失败/兜底逻辑：取码失败或解析失败 → 不再烧码，直接走 ptlogin 兜底；MQTT 连不上（connectFailed/subscribeFailed）→ 兜底 ptlogin；单张码 5 分钟超时或断开 → 换一张码，最多 6 张；Login 失败 → 换一张码；6 张都超时 → 显示“二维码已过期”。
- ptlogin 兜底：旧 `qqLoginFlow` 原样改名 `qqPtloginFlow`，逻辑未动；扫码页“换用 QQ 扫码（旧）”按钮调 `startQQPtloginLogin()`。

### 网易（主路 + 兜底）——精确改动
- 新主路：`neteaseLoginRun(useAndroidHeader: true)`——EAPI header **不含业务参数**（`headerBusiness: [:]`），其余与旧 EAPI 完全一致（DESKTOP profile、EAPI 密文、UA、Referer、requestId、二维码内容、轮询 800/801/802/803、803 后收会话）。
- 兜底：主路**取 key 失败**时（服务不可用/网络异常），再跑一次 `neteaseLoginRun(useAndroidHeader: false)`（旧 iOS 做法：header 含业务参数）。跑满 6 张码仍未登上、或二维码本地生成失败、或用户取消 → 不再重复，不烧请求。
- 其余网易逻辑未动：轮询仍是单张码 150 次、-462/8810/8821 继续轮询等验证、扫码后完成验证的文案。

### 未验证 / 风险（实话）
- **本机无 Xcode，全部代码只做了人工对照检查（无编译）**：括号平衡已过、所有引用（`qqSaveSession`、`captureCookies`、`fail`、`makeQRCode`、`QQDevice.userAgent`、`SourceEndpoints`）均与现有代码核对过；`neteaseLoginRun` 里一处 `return fail(...)`（旧代码的写法）在新函数里会是类型错误，已改成 `fail(...); return .exhausted`。
- **QQ 音乐扫码未经真机验证**：CreateQRCode/Login 是按 smali 原样移植，风险较低；**手写 MQTT v5 是 v11 风险最高的一块**（URLSessionWebSocketTask 未必发 `Sec-WebSocket-Protocol: mqtt`、服务端若强制子协议会拒连；非授权推送格式未在 smali 里核实，一律当“已扫码”处理、靠 5 分钟超时兜底）。若 MQTT 连不上，App 会自动兜底到 ptlogin 码（目前也被拒），用户可在扫码页手动切。
- **网易新路径未经验证**：网易限流到 **2026-11-28 12:30 CST** 才能测；-462 是服务端风控裁决，header 对齐是 smali 能核实到的唯一差异，**不保证一定修好**。记录为**未测试**，不要声称已修好。
- 未推 GitHub、未跑 CI（按任务要求，父代理负责推送与构建）。

### 给用户测的清单（等 IPA 装上后）
1. QQ：打开扫码登录 → 应出 QQ 音乐码（状态文案“用 QQ 音乐 App 扫码登录”）→ 用 QQ 音乐扫一扫扫码 → 点确认 → 应登录成功；若 MQTT 连不上会自动切 ptlogin 码（状态文案会变），或点“换用 QQ 扫码（旧）”手动切。
2. 网易（2026-11-28 12:30 限流解除后，5G、另一台手机扫、确认并完成验证，只试一次）：扫码 → 若 -462 不再出现即主路有效；若仍 -462，等轮询走完看是否 803。
3. 设置页应显示“iOS 版 v11”。
