# iOS v8 调研：网易扫码登录风控（-462/8821）

问题：iOS v7 网易扫码登录在 client/login 轮询时返 -462/8821（“网易要求完成验证”），
用户 2026-11-27 10:40 已关 VPN、用家里 Wi-Fi 仍复现。安卓版同一账号/网络登录正常。
本文件只做调研，不改源码。

## 1. iOS v7 现在发了什么（LoginService.swift neteaseLoginFlow，约 377–474 行）

- unikey：POST https://interface.music.163.com/api/login/qrcode/unikey，
  body 只有 `type=3`，头只有 Content-Type。
- client/login：POST https://interface.music.163.com/api/login/qrcode/client/login，
  body 只有 `key=<key>&type=3`，头同上。
- 无 User-Agent（只有 URLSession 默认的 CFNetwork UA，暴露为第三方 App）、无 Referer、
  无 Accept、无 Cookie、无设备参数；cookieJar 初始为空，轮询开始时不带任何 Cookie。
- 二维码内容 https://music.163.com/login?codekey=<key> 与安卓一致，不是问题。
- 关键：这两个明文接口本身是通的（本机实测返 200 + unikey、轮询返 801；用户 v3 曾到 802），
  -462/8821 是服务端对“这个客户端”的风控判定，不是接口错误。VPN 已排除为唯一原因。

## 2. 安卓版发了什么（smali，juhe-fix 解包）

文件：smali_classes4/io/github/currencortex/music/core/netease/
NeteaseGateway.smali、NeteaseTransport$request$3.smali、NeteaseCrypto.smali、
NeteaseClientProfile.smali、NeteaseEncoding.smali、NeteaseCredential.smali。

- 调用链：binding("ncmbind/qr/key") → official() → transport.request；
  binding("ncmbind/qr/check") → transport.request。两者都走默认值：
  NeteaseEncoding.DESKTOP + NeteaseClientProfile.DESKTOP（request$default 的默认值）。
- 业务参数：unikey 只有 {type: 3}；client/login 只有 {key: <unikey>, type: "3"}。
- transport 给每个 /api/ 请求自动加的指纹（DESKTOP）：
  os=pc、appver=3.1.17.204416、osver=Microsoft-Windows-10-Professional-build-19045-64bit、
  deviceId=<持久化 UUID>、channel=netease、__remember_me=true，
  外加 __csrf=""、requestId=<毫秒时间戳>_<1000–9999 随机数>。
- deviceId：NeteaseCredential 里持久保存，首次生成用 UUID.randomUUID()，之后不变。
- 请求体是 EAPI 加密的，不是明文表单。明文 JSON =
  业务参数 + "e_r": false + "header": {上面全部指纹参数 + __csrf + requestId}。
  加密（NeteaseCrypto.eapi(path, json)，已逐行核对）：
  digest = MD5("nobody" + path + "use" + json + "md5forencrypt") 的小写 hex；
  data = path + "-36cd479b6b5-" + json + "-36cd479b6b5-" + digest；
  params = AES-ECB/PKCS5Padding（密钥 "e82ckenh8dichen8"，16 字节）加密 data 后转大写 hex。
  只发一个表单字段 params。
- URL：https://interfacepc.music.163.com/eapi/login/qrcode/unikey
  与 .../eapi/login/qrcode/client/login（DESKTOP 域名 + "eapi/" 前缀；注意不是
  interface.music.163.com，也不是 music.163.com）。
- 请求头（无条件都加）：Accept: application/json、
  Referer: https://music.163.com/、
  User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0.0.0 Safari/537.36
  （桌面 Chrome UA，不是网易官方 App UA）、Cookie: <会话 Cookie 用 "; " 拼接>。
- NeteaseEncoding 只有 WEB / DESKTOP / LOG 三种；DESKTOP→EAPI，WEB→weapi。
  登录走 DESKTOP，不用 weapi。

## 3. 网上佐证

- NeteaseCloudMusicApi 文档（DeepWiki）：eapi 是“带详细设备信息的增强格式”，
  api 是“带 header 信息但不加密的直接调用”。与 smali 一致。
- Rust netease-music 库（跟随 NeteaseCloudMusicApi 4.32.0）：
  “PC 登录 Cookie 用于 weapi 与 interface 域名的 eapi 请求，带编码后的客户端 header Cookie”；
  “取 key 与轮询用同一个 client 实例，保证登录 Cookie 与设备标识一致”。
- 风控说明（QSmartAssistant 文档）：-462 是人工验证，randomCNIP / 假 realIP 绕不过。
  所以不要往“伪造 IP”方向走。

## 4. 推荐改动（按优先级）

### R1（首选，最有把握）：把安卓的 EAPI 请求原样复现到 iOS
证据：同一账号/网络下安卓这套请求能登录，iOS 的明文请求被风控；差的正是 EAPI 信封 +
桌面指纹 + 稳定 deviceId。改动点：
- deviceId：首次生成 UUID 存 Keychain，之后每次都用同一个。
- 两个接口都改走 https://interfacepc.music.163.com/eapi/login/qrcode/unikey
  与 .../eapi/login/qrcode/client/login，body 只发 params=<EAPI 密文>。
- header JSON 内容照第 2 节拼（含 os/appver/osver/deviceId/channel/__remember_me/
  __csrf=""/requestId，业务参数 key/type 同时放顶层与 header 内，顶层加 "e_r": false）。
- 请求头照第 2 节加（Accept、Referer、桌面 Chrome UA、Cookie）。
- Swift 实现注意：CryptoKit 没有 MD5、没有 AES-ECB；用 CommonCrypto
  （CCCrypt + kCCOptionECBMode + PKCS7，CC_MD5），无需第三方库。
- 发版前必须验算：用本机 Python 按 smali 常量复现 EAPI，
  拿同一组输入比对 Swift 实现的输出；再实测 unikey 返 200 且 key 可用。
  注意 JSON key 顺序不影响服务端解密后解析，但验算比对时要固定顺序。

### R2（便宜的对照实验，先做也行）：只加指纹，不加密
证据：改动最小，能测出“指纹 alone 是否够”。做法：保持现有
interface.music.163.com 明文接口，补桌面 Chrome UA + Referer + Accept，
body 里补 os/appver/osver/deviceId/channel/__remember_me/__csrf/requestId。
但要说明：明文请求本身就可能是被风控的信号，R2 失败不代表 R1 不行；
R2 只是用来定位，不应当作最终修复。

### R3（顺手做）：会话一致性
证据：Rust 库文档明确要求取 key 与轮询用同一实例、同一 deviceId 与 Cookie。
iOS 已是同一个 urlSession，但要确认 unikey 响应里的 Set-Cookie 真的发到了
轮询请求上，且两次调用用同一个 deviceId；deviceId 存 Keychain，不随启动重生。

### R4（诊断，顺手做）：风控首次出现的时机写进失败信息
把 -462 首次出现时是第几次轮询、有没有到过 802 写进 statusDetail。
能区分“客户端一上来就被标记”（指纹问题）与“确认那一步才被拦”（账号/确认环节问题），
下一轮测试少猜一次。

## 6. 实现前复核（v8 实现子任务，smali 逐行再核对）

- digest 小写 hex：`hex$lambda$0` 用 `"%02x"`；最终 params 大写 hex：eapi 末尾
  `hex(...).toUpperCase(Locale.ROOT)`；AES 为 `AES/ECB/PKCS5Padding`（CBC 是别处用的）。
- digest/data 用的 path 是完整 `$path`（`/api/login/qrcode/unikey`，带 `/api` 前缀）；
  URL 是 base `https://interfacepc.music.163.com/` + 前缀 `eapi/` + path 去掉 `/api/`
  前缀（`removePrefix("/api/")`，line 696）→ `https://interfacepc.music.163.com/eapi/login/qrcode/unikey`。
- header 是字符串值全集：profile `{os:"pc", appver:"3.1.17.204416", osver:"Microsoft-Windows-10-Professional-build-19045-64bit"}`
  + `{deviceId, channel:"netease", __remember_me:"true"}`（字符串 "true"）+ 业务参数 map（v3）
  + `__csrf:""` + `requestId:"<毫秒>_<1000–9999>"`（ThreadLocalRandom.nextInt(1000, 10000)）。
  顶层 JSON = 业务参数 + `"e_r": false` + `"header": {...}`（`$data` 逐项 put → e_r → header）。
- 业务参数类型：unikey 顶层 `{type: 3}`（数字）；client/login 顶层 `{key, type: "3"}`（字符串）；
  header 内业务参数一律字符串（`"3"`）。
- 请求头：Accept `application/json`、Referer `https://music.163.com/`、桌面 Chrome UA、
  Cookie 用 `"; "` 拼接（line 1539）；body 只发 `params` 一个表单字段。

## 5. 不建议走的方向

- type=1 / 换回 music.163.com：v4 已证实 type=1 同样 -462。
- 伪造 realIP / randomCNIP：公开资料说 -462 绕不过，且直接客户端请求没有代理层可挂。
- 改二维码内容：与安卓一致，已排除。
- 冒充网易 iOS 官方 App 的 UA / 移动端 EAPI：没有证据表明官方 iOS 客户端的
  deviceId 生成方式与密钥与桌面版相同；桌面版是已被证实可行的路径，别另起一套。

## 7. 实现

### 7a. Python 验算（已通过，/tmp/eapi_verify.py）
- 固定向量（deviceId `11111111-…-555555555555`、requestId `1700000000000_1234`、
  path `/api/login/qrcode/unikey`）：digest `299d9ebb35a748f2295838b8956b49ba`（小写 32 位），
  params 736 字符大写 hex，openssl 解密回数据与原文一致。
- 真端点实测（本机）：POST `https://interfacepc.music.163.com/eapi/login/qrcode/unikey`
  → HTTP 200 `{"code":200,"unikey":"b4fea8e5-…"}`；同一 deviceId 轮询
  `.../eapi/login/qrcode/client/login` → HTTP 200 `{"code":801,"message":"等待扫码"}`。
### 7b. Swift 实现（v8，本地完成，未推送）
- 改动文件（仅 2 个，无新文件，pbxproj 不用动）：
  - `JuheMusic-iOS/Services/LoginService.swift`：新增 `NeteaseEAPI`（MD5 小写 hex、AES-128-ECB/PKCS7
    大写 hex、params 组装，全部 CommonCrypto，无第三方库）与 `NeteaseDeviceID`（UUID 小写、Keychain
    持久化，取 key 与轮询共用）；新增 `neteaseEAPIRequest(apiPath:payload:headerBusiness:deviceId:)`
   （URL `interfacepc + eapi/ + 去 "/api/" 前缀`，body 只发 `params=`，头 Accept/Referer/桌面 Chrome UA/
    Cookie 罐，requestId 现算）；`neteaseLoginFlow` 的取 key 与轮询全部改走 EAPI，deviceId 在流程开头
    解析一次全程共用，unikey 响应显式收 Cookie；-462/8810/8821 失败信息改为
    `网易要求完成验证（第 N 次轮询，已扫码待确认/未扫码）`（R4，旧文案里的“关掉 VPN”已删，VPN 不是原因）。
    QQ 相册交接、二维码显示、轮询次数、外层 6 张码刷新均未动；QQ SDK 不在 v8 内。
  - `JuheMusic-iOS/Views/SettingsView.swift`：版本号改为“iOS 版 v8”（2 处）。
- 实现中修掉的两个问题：① -462 文案的插值少写了一个 ASCII `)`（`\(sawScanned ? … "未扫码"））`），
  导致字符串失控吞掉后面 4 个 `}`，被 Swift 感知括号检查抓到，已补为 `…"未扫码")）"`；
  ② `CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding)` 的多余包装去掉，直接传
  `kCCOptionECBMode | kCCOptionPKCS7Padding`（OptionSet 下 `CCOptions(...)` 包一层会类型错）。
- 验证：Python EAPI 固定向量 + 真端点实测通过（见 7a）；Swift 感知括号检查（处理 `\(…)` 嵌套插值）
  24 个 Swift 文件全部平衡（粗糙计数器曾误报，见 v4 教训）；旧明文端点 `interface.music.163.com`
  在源码中已无残留；两份本地拷贝（`~/workspace/ios-app/` 与 `~/workspace/ios-push/ios/`）diff 为空。
  本机无 Xcode，未编译；GitHub Actions 编译待推送后看结果。
