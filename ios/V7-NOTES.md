# iOS v7 登录修复笔记

## 2026-11-27 10:03 接手
v6 真机反馈：QQ 确认后仍没反应；网易唤起客户端后进不到登录界面。用户硬要求：**不用电话加密码登录；两家只走“唤起本机 App 确认登录”**。

## 诊断 0：先把 v6 的手机号登录删掉（用户明确不要）
- 删 `neteasePhoneLogin` + 纯 Swift `MD5`（LoginService.swift）；
- 删 `Views/PhoneLoginView.swift`（文件 + pbxproj）；
- 删 QRLoginView 里的“手机号+密码登录”按钮与 sheet；
- 删 WKWebView 密码登录：`Views/WebLoginView.swift`（文件 + pbxproj）、`qqWebLoginURL`、`finishWebLogin`；
- 设置页“iOS 版 v7”，关于文案同步改。

## 诊断 1：网易深链——查实了，结论：没有能直接进登录确认页的深链；可靠的同机路是“存二维码到相册 + 在网易云扫一扫里从相册扫码确认”

### 查到的依据（全部是公开来源 + 本机实测）
1. **Universal Link 不覆盖 /login（本机实测）**：`curl https://music.163.com/apple-app-site-association`（与 `/.well-known/` 同一份，CMS 签名包里的 JSON）——applinks 只含 `/m/applink`、`/m/applink/`、`/m/applink/emptydl`、`/m/applink/emptydl/`，两个 appID 均为 `*.com.netease.cloudmusic`。`/login` 不在其中，所以直接 open `https://music.163.com/login?codekey=xxx` 只会进 Safari，不会进网易云 App。v3 的说法复核无误。
2. **cloudmusic://open?url= 只开站内网页，不进登录确认页（v5/v6 真机证实 + 网易技术团队文章佐证）**：网易技术团队 SegmentFault 文章《构建基于 iOS 模拟器的前端调试方案》明确写 `cloudmusic://open?url=xxx` 是“在 App 中打开页面”（站内 WebView），不是登录动作。`music.163.com/login?codekey=xxx` 本身就是一个扫码登录页（页里还是二维码），在 WebView 里打开它只会再看到二维码，不会有原生确认按钮——这正是用户 v6 反馈“App 打开了但没跳到登录/确认页”的原因。v5 的 URLQueryItem 编码修得没错，但修的是编码，不是通道。
3. **公开的 orpheus:// / cloudmusic:// 清单里没有登录动作**：多份 scheme 清单（blog.want.biz；GitHub WengYuehTing/url-scheme-collection；suyi.vercel.app）列出的网易云动作只有 recognize（听歌识曲）、download（本地音乐）、radio（私人FM）、playlist/<id>、song/<id>、artist/<id>、nm/user/home?id=，以及 QQMusicDay30 提到的 `orpheus://` + base64 `{"type":"playlist","id":…,"cmd":"play"}`（播歌单）。没有任何 login / qrcode / scan 动作；扫一扫一栏里也没有网易云（只有微信/支付宝/QQ 等）。
4. **安卓侧本家实现就是相册扫码（smali 实证）**：`LoginQrHandoffKt.smali`（安卓聚合音乐自己的同机登录交接）：
   - `tryOpenNeteaseQr`：只对 `https://music.163.com/login` 拼 `ACTION_VIEW` intent 并限定包名 `com.netease.cloudmusic`；失败 toast“网易云未接管登录链接，请保存二维码并从相册扫码”。
   - `saveQrAndOpenApp`：把二维码 bitmap 存相册（MediaStore，SDK≥29），再 `getLaunchIntentForPackage` 打开目标 App，toast“二维码已保存，请在<App>扫一扫中选择相册”；App 未装则 toast“二维码已保存；未找到< App>，请使用已登录的设备扫码”。
   - 也就是说，安卓本家对网易的同机登录也是“开 App + 相册扫码确认”这一条路，没有别的深链。
5. **Soundiiz 官方帮助中心同样写明这条路（第三方独立来源）**：https://support.soundiiz.com/hc/zh-cn/articles/360015581600 ——“在同一部手机上连接？将二维码保存到相册，在网易云音乐的扫一扫中选择这张图片，确认连接后返回 Soundiiz。”

### v7 网易做法（只用核实过的）
- 按钮改为“保存二维码并打开网易云 App”：把当前二维码存相册（`UIImageWriteToSavedPhotosAlbum`，需重新加回 `NSPhotoLibraryAddUsageDescription`），然后用 `cloudmusic://`（打不开则 `orpheus://`）只把网易云 App 打开；页上提示写清三步：网易云 App → 扫一扫 → 相册 → 选这张二维码 → 点确认。
- 轮询继续跑：用户在网易云扫一扫里确认后，key 走 802→803，轮询照常收 803 存会话。
- 删 `openNeteaseAppForLogin` 的 cloudmusic://open?url= 走法（已证实到不了确认页）；二维码本身保留（另一台设备扫码仍可用）。
- `LSApplicationQueriesSchemes` 保留 cloudmusic、orpheus（只用来打开 App）。

## 诊断 2：QQ 深链——查实了，结论：没有任何公开深链能让 QQ 原生处理 ptlogin2 二维码；同机可靠的只剩 QQ SDK 一键登录

### 查到的依据
1. **ptlogin2 二维码 token 只有 QQ 扫码器原生处理才会更新状态（v3–v6 真机反复证实）**：网页/内置浏览器里的确认（mqqapi://forward/url，v5）不更新 token；Safari/下载页更不用说。txz.qq.com 的 AASA 请求 302 到 im.qq.com/mobileqq/（本机复核），无 Universal Link。
2. **QQ 扫一扫有公开 scheme，但解不了同机问题**：GitHub WengYuehTing/url-scheme-collection 列出 `mqqapi://qrcode/scan_qrcode?version=1&src_type=app`（QQ 扫一扫）。它只能打开扫码器界面；码在同一台手机屏幕上，摄像头扫不到；而**相册识别登录二维码已被 QQ 安全策略拦截**（v3 真机：存相册后在 QQ 扫一扫里选图，QQ 弹“本次请求不支持图片识别或长按扫描二维码授权，请通过摄像头扫一扫重新授权登录”）。所以开扫码器也走不通。
3. **公开的 qqmusic:// 清单里没有登录动作**：只有 playSonglist、myTab、today、recognize、resumeSong 等（v5 已核），无登录路径。
4. **QQ SDK 一键登录是腾讯官方的唯一同机路（博客园 cnblogs.com/Hakim/p/5736886.html，TencentOpenAPI 官方流程）**：open.qq.com 注册 → 拿 appid → 引 TencentOpenAPI SDK → Info.plist 配 URL Types `tencent<appid>` + LSApplicationQueriesSchemes（mqqapi、mqq、mqqOpensdkSSoLogin、mqqconnect 等）→ App 入口接 openURL 回调 → `TencentOAuth authorize`。没有 appid 就接不通。

### v7 QQ 做法（新增关键证据：安卓本家对 QQ 登录也提供相册交接，目标含 QQ 音乐）
- 安卓 smali 实证：`QqAccountScreenKt.smali` 里二维码交接提供三个目标 App：`com.tencent.qqmusic`（qqmusic）、`com.tencent.mobileqq`（qq）、`com.tencent.mm`（wechat），走的都是同一个 `saveQrAndOpenApp`（存相册 → 打开 App → 在扫一扫里选相册）。也就是说，安卓本家认为 QQ 登录的同机交接也是相册扫码，QQ 音乐是首选目标。
- v3 在 iOS 上被拦截的是 **QQ App** 的扫一扫（“本次请求不支持图片识别或长按扫描二维码授权”）；**QQ 音乐的扫一扫从未在 iOS 上试过**。v7 的 QQ 同机按钮改为“保存二维码并打开 QQ 音乐 App”：存相册 → `qqmusic://` 打开 QQ 音乐 → 提示在 QQ 音乐扫一扫里选相册里的二维码确认。这是目前唯一没试过、且有安卓本家实现背书的 QQ 同机路。
- 若 QQ 音乐的扫一扫也拦截相册识别，则 QQ 同机只剩 QQ SDK 一键登录：v7 把 SDK 接入点做扎实——Info.plist 加 URL Types 占位 `tencent0000000000`（待用户拿 appid 后替换）、LSApplicationQueriesSchemes 加回 mqq、mqqapi、mqqOpensdkSSoLogin；App 入口（JuheMusicApp.swift）加 `.onOpenURL` 回调占位；LoginService 里 `qqSDKLogin()` 入口写清启用条件（需 open.qq.com 注册拿 appid + 引 TencentOpenAPI SDK）。**如实写清，不假装 SDK 已接好。**
- 删 WKWebView 密码登录入口与相关收会话函数；删 mqqapi 直跳（v6 已删，不再加回来）；不加“打开 QQ 扫一扫”按钮（`mqqapi://qrcode/scan_qrcode` 只能开扫码器界面，码在同一台手机屏幕上摄像头扫不到，相册识别又被 QQ 堵死，按钮只会让用户白跑一趟）。
- 二维码 + 轮询保留：另一台设备的 QQ 摄像头扫码仍是已验证能走通的路；轮询/收会话复查见诊断 3。

## 诊断 3：两家轮询/收会话复查 ✅（v7 已查，无结构问题；只把单张码窗口放宽到 5 分钟）
- QQ：ptqrlogin 参数与 52pojie 参考实现、smali 一致（appid 716027609、daid 383、pt_3rd_aid 100497308、u1=login_jump）；hash33 与参考一致（h=0，h=h*33+c，& 0x7fffffff）；ptuiCB 解析：0 成功（取 args[2] 跳转 URL + args[5] 昵称）、67 已扫、66 等待、65/68 过期；成功后跟跳转 + check_sig 收 Cookie → qqSaveSession（要求 uin 非空）。链路形状无错。v6“确认后没反应”最可能发生在 WKWebView 密码登录那条（已删）或用户确认的是旧码（刷新孤儿化）——v7 把单张码轮询从 90 次（≈3 分钟）放宽到 150 次（≈5 分钟），降低交接中途换码的概率。
- 网易：unikey + client/login 均走 interface.music.163.com + type=3（POST 表单）；803 收响应体 cookie 串 + profile → neteaseFinishLogin（MUSIC_U 在即算成功，accountID 兜底 "netease"）；802 置 .scanned；800 过期触发外层换码；-462/8810/8821 显式提示（文案已去掉“改用账号登录”，因手机号登录已删）。链路形状无错；单张码窗口同样放宽到 150 次 ≈ 5 分钟。
- 两家外层自动刷新（6 张码）保留；状态显示（statusDetail）保留。

## 实施（v7 代码改动，2026-11-27 10:1x CST ✅）
- **删手机号登录**：`LoginService.swift` 删 `neteasePhoneLogin`（POST /api/w/login/cellphone）与纯 Swift `MD5` enum；删 `Views/PhoneLoginView.swift`（文件 + pbxproj 清单）；`QRLoginView` 删“手机号+密码登录”按钮与 sheet；设置页 About 与“账号密码只在登录那一刻用”文案改掉。
- **删 WKWebView 密码登录**：删 `Views/WebLoginView.swift`（文件 + pbxproj 清单）；`LoginService.swift` 删 `qqWebLoginURL` 与 `finishWebLogin`（只被它用，无残留）；`QRLoginView` 删“用 QQ 号密码登录”按钮与 sheet；`qqSaveSession` 注释里的“与网页登录共用”改掉。
- **网易/QQ 同机登录改走存相册交接**：新增 `saveQRAndOpenNeteaseApp()`（存相册 → `cloudmusic://`，兜底 `orpheus://`）与 `saveQRAndOpenQQMusicApp()`（存相册 → `qqmusic://`），共用 `saveCurrentQRAndOpenApp(appName:schemes:)`：`PHPhotoLibrary.performChanges` + `PHAssetChangeRequest.creationRequestForAsset(from: image)` 存当前二维码（`import Photos`），失败时提示用户截屏保存、仍尝试打开 App；成功后提示“在扫一扫 → 相册 → 选这张二维码 → 点确认登录”。`cloudmusic://open?url=` 已删（只开站内网页，到不了确认页）。QR 页按钮与提示文案全部改成这条路；二维码本身与轮询保留。
- **QQ SDK 接入点做扎实（未接通）**：`Info.plist` 加 URL Types 占位 `tencent0000000000`（拿到 appid 后替换）、LSApplicationQueriesSchemes 加 `qqmusic`/`mqq`/`mqqapi`/`mqqOpensdkSSoLogin`；`JuheMusicApp.swift` 加 `.onOpenURL` 回调占位（目前忽略所有 URL）；`LoginService.qqSDKLogin()` 入口写清启用条件（open.qq.com 注册拿 appid + 引 TencentOpenAPI SDK），调用时只置状态提示，不崩。
- **Info.plist**：加回 `NSPhotoLibraryAddUsageDescription`（保存登录二维码到相册，以便在扫一扫里从相册选图确认登录）。
- **轮询**：两家单张码轮询从 90 次（≈3 分钟）放宽到 150 次（≈5 分钟），给相册交接留足时间；外层自动刷新（6 张码）与状态显示保留；风控文案去掉“改用账号登录”。
- **版本号**：设置页两处改“iOS 版 v7”，About 文案改 v7 描述；“车机版的 v1”旧行改“车机版的 v5”。
- **本地静态检查 ✅**：全部 Swift 文件括号平衡；pbxproj 由 `tools/gen_pbxproj.py` 重跑生成，磁盘 23 个 Swift 文件全部在 pbxproj 内、WebLogin/PhoneLogin 已不在；Info.plist 经 plistlib 校验合法；代码内无 `neteasePhoneLogin`/`finishWebLogin`/`qqWebLoginURL`/`openNeteaseAppForLogin`/`MD5` 残留（仅 DownloadService 注释里提 MD5 校验未实现，与登录无关）；`~/workspace/ios-app/` 与 `~/workspace/ios-push/ios/` diff 为空。
- **本地能验的已验**：交接不拼登录 URL——存的是已生成的二维码图、开的是裸 App scheme（`cloudmusic://` / `orpheus://` / `qqmusic://`），均在 LSApplicationQueriesSchemes 内；`PHPhotoLibrary` 存图 API 形状已核对。本机无 Xcode，编译仍需 GitHub Actions 驗。
- **未验证、如实说明**：QQ 音乐的扫一扫能否从相册识别登录二维码，在 iOS 上从未试过（QQ App 的会被拦截已证实）；若 QQ 音乐也拦截，QQ 同机只剩 QQ SDK 一键登录，需用户在 open.qq.com 注册应用拿 appid。
