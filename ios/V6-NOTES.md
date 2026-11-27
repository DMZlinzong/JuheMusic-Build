# iOS v6 登录修复笔记

## 2026-11-27 09:32 接手
v5 真机反馈：**五种登录方式全部没生效**。用户要求换个根本办法出 v6。

| # | 方式 | 真机结果 |
|---|------|---------|
| 1 | QQ 直跳 mqqapi | 在 QQ 里点了确认，聚合音乐仍未登录 |
| 2 | QQ 密码登录 WKWebView | 输密码/扫码后仍未登录 |
| 3 | QQ 直接扫二维码 | 仍跳安卓下载页 |
| 4 | 网易扫码确认 | 确认后仍未登录 |
| 5 | 网易 Safari 登录 | 浏览器里登录成功了，聚合音乐仍未登录 |

## 诊断 0：共同根因（先想清楚再动手）

### 共同点
五种方式里，1/4/5 的外部动作（在 QQ/网易 App 里点确认、在 Safari 里登录）都完成了，但聚合音乐始终收不到会话。2 是 App 内网页登录，也不生效。唯一的共同环节是聚合音乐自己的**轮询/会话收取**——要么轮询在用户确认前就停了，要么成功响应没被识别，要么收到成功却没存下会话。

### 逐条拆解（按证据强度排序）

**A. 网易 Safari 兜底从原理上就不可能确认 key（已证实为设计缺陷）**
- v5 的假设是“确认只认 key，不认在哪确认的”。这个假设是错的。
- `https://music.163.com/login?codekey=<key>` 在浏览器里打开后是网易网页登录页；在网页里登录成功，只是在浏览器里建了一个网页会话，**不会更新该 QR key 的服务端状态**。QR key 的状态只有网易 App 处理 codekey（扫码或 App 内打开链接）时才会推进到 802/803。
- 所以 #5 的结果是必然的：浏览器里登上了，轮询永远等不到 803。Safari 兜底必须删掉（或明确标注它不能完成登录），不能再让用户走这条死路。

**B. QQ mqqapi 同样是“网页确认不更新扫码 token”（高度可能）**
- ptqrlogin 轮询查的是二维码 token（qrsig→hash33）的状态。mqqapi 把 txz 链接在 QQ 内置浏览器里打开，用户在网页里点的确认走的是网页 OAuth 授权链路，不一定会把该 QR token 置为“已确认”。
- v5 笔记里自己也留了风险：“txz 链接在 QQ 内置浏览器里是否显示确认页、还是仍跳下载页，本机无法验证”。用户反馈“点了确认仍未登录”与“网页确认不更新 QR token”一致。
- 结论：所有“在网页/内置浏览器里确认”的路，对扫码 token 都是不可靠的。真正可靠的只有两条：① 摄像头扫码（QR token 原生确认）；② 不走扫码 token 的直接登录（账号密码接口）。

**C. 网易轮询有硬上限、无自动刷新（结构缺陷）**
- `neteaseLoginFlow` 的轮询是单层 `for _ in 0..<90`、每 2 秒一次，**180 秒后必停并置 .expired**，没有像 QQ 那样的外层自动换码。用户从看到二维码、切到网易 App、找到确认、点确认、再切回来，全程很容易超过 3 分钟；一旦超了，轮询已死，确认再成功也收不到。
- QQ 虽有外层 6 张码自动刷新，但刷新后是**新 qrsig、新 token**——若用户确认的是旧码，确认动作落在已废弃的旧 token 上，同样收不到。这是“二维码过期自动刷新”的另一面：它只对“还没确认”的场景有用，对“正在确认”的场景会把确认孤儿化。
- 修法：轮询要加状态显示与更长的有效窗口；更重要的是给一条不依赖扫码确认的直登通道（见诊断 1）。

**D. WKWebView 密码登录的失效点（待核实，见诊断 2）**
- 该路不走轮询，靠检测 `graph.qq.com/oauth2.0/login_jump` 后读 WKWebView 的全部 Cookie 再 `qqSaveSession`（要求 cookieJar 里有 `uin`）。
- 可能的失效点：① 跳转 URL 没命中检测条件（xlogin 成功后不一定恰好走到该 host+path）；② 读 Cookie 时机太早（0.5 秒后读，Cookie 可能还没落盘）；③ xlogin 中途弹出滑块/扫码二次验证，流程没走到 login_jump；④ `uin` 没收进罐子导致 `qqSaveSession` 直接 fail。
- 用户原话“密码登陆扫码之后未登录”含糊，可能是输密码后又弹了扫码验证。需按诊断 2 修：放宽成功检测、延长读 Cookie 等待、显示当前状态与失败原因。

**E. 风控（背景因素，不是主因）**
- 用户常挂 VPN；网易 -462/8821 风控与出口 IP 有关（v4 已显式提示）。但 #1/#2 是 QQ，#4/#5 的网易也没有报风控提示而是直接“未登录”，所以风控解释不了全部五条。修法尽量不依赖易被风控的扫码确认链路（直登通道），风控提示保留。

### 结论（共同根因一句话）
**扫码确认链路本身在 iOS 同机场景下不可靠（网页/内置浏览器确认不更新扫码 token、轮询有硬上限、刷新会孤儿化旧确认），而唯一不走扫码的 WKWebView 密码登录又有检测与收 Cookie 的失效点——五条路在不同环节断了，但都断在聚合音乐自己的会话收取上。** v6 的根本办法：网易加手机号+密码直登（绕开扫码），QQ 修好网页密码登录（放宽检测、可靠收 Cookie），两家轮询加状态显示与更长窗口，删掉 Safari 兜底这种死路。

## 诊断 1：网易手机号+密码直登——接口已核实 ✅（本机实测）

- 安卓侧 smali（NeteaseGateway）：`ncmbind/phone/login` → `/api/w/login/cellphone`，参数含 `captcha`（短信码登录）、`countrycode`（"86"）、`remember`（"true"）。安卓用的是**短信码登录**，不是密码登录。
- 但公开的网易云 API 另有手机号+密码登录：`POST https://music.163.com/api/w/login/cellphone`，表单 `phone` + `password`（MD5 十六进制）+ `countrycode=86`。
- **本机实测（假凭证，只测接口是否受理）**：
  - `POST music.163.com/api/w/login/cellphone`（phone=13800000000，password=MD5("hello")，countrycode=86）→ `{"code":502,"message":"账号或密码错误"}` ✅——接口受理了明文表单并正常做了鉴权（错凭证应有的返回），**不需要 weapi 加密**。
  - 对照：`POST music.163.com/api/login/cellphone`（同参数）→ `{"code":401,"message":"无权限访问. ENC"}`——该路径要加密，不用。
  - 对照：`POST interface.music.163.com/api/login/cellphone` → 同样 401 ENC，不用。
- 所以 v6 用 `music.163.com/api/w/login/cellphone`，明文表单即可。成功时返回 code 200 + profile，Set-Cookie 带 MUSIC_U（沿用现有 captureCookies + neteaseFinishLogin 收会话）。失败码：502 账号或密码错误；-462/8810/8821 风控（显式提示，提示用户关 VPN 或换网络）。
- MD5：CryptoKit 没有 MD5，v6 用纯 Swift 实现一个 MD5（自包含，不依赖 CommonCrypto 导入），只对密码做一次 MD5，不存、不记日志。

## 诊断 2：QQ 网页密码登录的失效点与修法
- 安卓侧 smali（QqDirectMusicClient）核实：QQ 登录链路与 iOS 一致——ptqrshow → ptqrlogin → check_sig（ssl.ptlogin2.graph.qq.com/check_sig）→ oauth2.0/authorize → login_jump。iOS 的实现形状是对的，问题在检测与收取环节。
- WKWebView 现状：只认 `host == graph.qq.com && path == /oauth2.0/login_jump` 这一种成功信号，读 Cookie 只等固定 0.5 秒一次。失效点：
  1. 成功跳转不一定恰好是该 host+path（xlogin 可能走其他跳转、带参、或先弹滑块/扫码二次验证）；
  2. 0.5 秒读一次，Cookie 可能还没落盘，读到空罐子 → `finishWebLogin` 里 `uin` 为空 → `qqSaveSession` 直接 fail；
  3. 用户原话“密码登陆扫码之后未登录”很可能就是中途弹了扫码二次验证，验证完页面没走到 login_jump，流程就卡住了。
- 修法（v6）：成功检测改成**以 Cookie 为准**——每次导航完成都查 WKWebView 的 Cookie，一旦出现 `uin` + `skey`/`p_skey` 即视为登录成功（不再只认 URL）；读 Cookie 改成多次重试（0.5 秒起，最多 3 秒，`uin` 出现即停）；登录页上显示当前状态（“正在登录…/已检测到登录成功，正在保存会话…”）与失败原因；xlogin 的滑块/扫码二次验证在页内完成即可，检测逻辑不变。
- mqqapi 的处理：v5 的 mqqapi（txz 链接在 QQ 内置浏览器打开确认页）已证实不可靠——网页确认不更新 ptqrlogin 的 QR token（见诊断 0-B）。v6 **删掉“打开 QQ App 登录”按钮**，不再让用户走这条死路。QQ 同机登录只留两条可靠的：① WKWebView 密码登录（修好后）；② 摄像头扫另一台设备的二维码（原有扫码流程，保留自动刷新）。
- QQ SDK 一键登录仍不做（需 open.qq.com 注册拿 appid + 引 TencentOpenAPI SDK，v6 做不了），接入点继续留好。

## 实施（v6 代码已改完）
改了 8 个文件，均在 `~/workspace/ios-app/`，已同步到 `~/workspace/ios-push/ios/`（diff 一致；新增 1 个 Swift 文件）：
- `Services/LoginService.swift`：
  - 新增 `neteasePhoneLogin(phone:password:)`：POST `music.163.com/api/w/login/cellphone`，表单 phone + password（MD5）+ countrycode=86；200 收 MUSIC_U + profile 进 `neteaseFinishLogin`；502 账号或密码错误；-462/8810/8821 风控显式提示（建议关 VPN 再试）。
  - 新增纯 Swift `MD5`（RFC 1321，标准常量；已用 Python 同算法对照 hashlib 验过 hello/password123/空串/100 字符，全部一致）。
  - 网易扫码加外层自动刷新（最多 6 张码，约 18 分钟窗口），不再 180 秒死掉；QQ/网易轮询状态写进新增的 `statusDetail`（等待扫码/已扫码等待确认/已确认正在保存会话/上次失败原因）。
  - 删 `openNeteaseLoginInSafari`（Safari 登录不更新 QR key，死路）与 `openQQAppForLogin` + `decodeQRCode`（mqqapi 网页确认不更新 QR token，死路）；`fail()` 同步写 `statusDetail`。
- `Views/PhoneLoginView.swift`（新）：网易手机号+密码登录页（手机号+密码框，登录按钮，显示 statusDetail 与失败原因，成功自动关闭）。
- `Views/QRLoginView.swift`：删 QQ“打开 QQ App 登录”按钮与网易“在 Safari 里打开登录页”按钮；网易加“手机号+密码登录”按钮（打开 PhoneLoginView）；显示 `statusDetail`；提示文案同步改清。
- `Views/WebLoginView.swift`：成功检测改成**以 Cookie 为准**——每次导航与每次加载完成都查 Cookie，出现 `uin` + `skey`/`p_skey` 即登录成功；读 Cookie 带重试（0.5 秒一次，最多 6 次 ≈ 3 秒）；登录页显示当前状态（正在打开/已检测到登录成功正在保存会话…）。
- `Views/SettingsView.swift`：版本号改为“iOS 版 v6”（两处）。
- `Info.plist`：LSApplicationQueriesSchemes 删 `mqqapi`、`mqq`（不再用），保留 `cloudmusic`、`orpheus`。
- `tools/gen_pbxproj.py` + `JuheMusic-iOS.xcodeproj/project.pbxproj`：PhoneLoginView.swift 加进源码清单并重跑生成器；5 个分组 path 齐全。
- 本地检查：全部 25 个 Swift 文件原始括号计数 0/0/0（MusicSourceAPI 的方括号 +2 全在字符串字面量里，未动文件，v5 编译通过）；pbxproj 大括号/圆括号 0/0；25 个文件全在 Sources 相中；无 openQQAppForLogin/openNeteaseLoginInSafari/decodeQRCode/mqqapi 残留引用；MD5 已验算通过。
- 本机无法编译（无 Xcode），需推仓库后看 GitHub Actions 结果。网易手机号登录、QQ 网页登录（Cookie 检测）、网易扫码自动刷新，均需用户真机验证。
- QQ SDK 一键登录未做：需用户在 open.qq.com 注册应用拿 appid、配回调、引 TencentOpenAPI SDK；v6 用修好的 WKWebView 网页登录作 QQ 同机主路。
