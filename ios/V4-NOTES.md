# iOS v4 登录修复笔记

## 2026-11-27 08:38 接手
v3 真机反馈：QQ 相册扫码被 QQ 安全策略拦截；网易扫码后卡在“已扫码请确认”不进 803。

## 诊断 1：网易 802 卡住不进 803——已定位 ✅（根因：旧接口被风控 + 风控码被静默吞掉）
- 现象：轮询走到 802（“已扫码，请在手机上点确认”），用户在网易 App 里点确认后一直卡加载页。
- 本机实测旧接口：`GET music.163.com/api/login/qrcode/unikey?type=1` 取 key 正常；`GET/POST client/login?key=&type=1` 返回 801 正常；缺 `type` 报 400“参数错误”。即轮询请求形状本身没错，801/802 能正常返回。
- 根因（公开资料，YesPlayMusic issue #2493，2026-10-18）：网易对旧版第三方客户端的登录接口做了风控。扫码/确认后，旧 `type=1` 接口返回的不是 802/803，而是风控响应：`{"code":-462,"message":"请完成验证操作"}`（verifyType 40，verifyUrl 在 st.music.163.com/encrypt-pages）或 `{"code":8821,"message":"请切换其他登录方式或升级新版本再试"}`。v3 的 iOS 轮询 `switch code` 里 `default: continue`，把 -462/8821 全部静默吞掉继续轮询，于是界面一直停在“已扫码请确认”，无任何报错——与用户症状完全一致。
- 新版接口（同一 issue 验证可用，@neteasecloudmusicapienhanced/api 4.41.1 已切过去）：`POST https://interface.music.163.com/api/login/qrcode/unikey` 与 `/api/login/qrcode/client/login`，表单 `type=3`。
- 本机实测新接口（2026-11-27）：POST unikey（type=3）→ `{"code":200,"unikey":"..."}` ✅；POST 与 GET client/login（key + type=3）→ `{"code":801,"message":"等待扫码"}` ✅。二维码内容不变，仍是 `https://music.163.com/login?codekey=<key>`。
- 修法：网易 unikey + client/login 全部改走 `interface.music.163.com` + `type=3`（POST 表单）；轮询里把 -462/8810/8821 等风控码显式处理，给用户明确提示（“网易要求完成验证，请换个网络重试或改用账号登录”），不再静默 `continue`。

## 诊断 2 续：网易同机唤起（已定 ✅）
- `orpheus://` 只有识别/本地/FM/歌单/歌曲路径，无公开登录路径；`music.163.com/login` 不在 AASA 覆盖内，直接 open 只进 Safari。
- 网易技术团队自己的文章（SegmentFault）提到 App 支持 `cloudmusic://open?url=xxx` 在 App 内打开页面。v4 采用：按钮“在网易云 App 里确认登录”→ 优先 `cloudmusic://open?url=<登录链接>`，打不开退到 `orpheus://`（只打开 App）；轮询继续跑，确认后自动进 803。`cloudmusic://` 为网易自家文档中的 Scheme，但真机是否把登录链接当作确认页打开未经验证；二维码扫码（另一台设备）仍可用。Info.plist 加 `cloudmusic`、`orpheus` 到 LSApplicationQueriesSchemes。

## 诊断 3：QQ 同机登录（已定 ✅）
- v3 的“存相册 + mqq:// 拉起 QQ 扫相册”已被 QQ 安全策略堵死：QQ 弹“本次请求不支持图片识别或长按扫描二维码授权，请通过摄像头扫一扫重新授权登录”。
- 安卓侧核实（QqDirectMusicClient.smali）：扫码成功后还会 POST `graph.qq.com/oauth2.0/authorize`（response_type=code，redirect_uri=`https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/`，scope=get_user_info,get_app_friends，state=p_skey），把 ptlogin2 会话换成 OAuth code；会话核心是 `p_skey`/`uin` 等 Cookie，播放时作 Cookie 头用。
- 候选评估：
  - ① QQ SDK 一键登录（TencentOpenAPI + open.qq.com 注册 + tencent<appid>:// 回调）：正统做法，但需用户在 open.qq.com 注册应用拿 appid、配回调，还要把 TencentOpenAPI SDK 引进工程，v4 做不了、也测不了。记为长期正途，v4 不做。
  - ② 应用内网页账号密码登录（WKWebView 打开 ptlogin2 xlogin 页，用户输 QQ 号密码，App 读 Cookie 收会话）：**v4 采用**。无需注册；xlogin 本机实测返回 200（285KB 登录页）；密码只在 QQ 登录页内输入，App 不读密码、不注入 JS；登录成功跳转到 `graph.qq.com/oauth2.0/login_jump` 时读全部 Cookie，再走一次 check_sig 补齐，与扫码流程同格式存会话。风险：QQ 登录页可能弹滑块验证（网页内可完成）。
  - ③ 直接 open(txz 链接)：已证实只会进下载页，不做。`mqq://` 无公开的带 key 拉起授权页路径，不编假深链。
- 修法：删掉 v3 的存相册按钮与 saveQRAndOpenQQ；扫码页加“用 QQ 号密码登录”按钮，打开 WKWebView 登录页；删 Info.plist 的 NSPhotoLibraryAddUsageDescription 与 mqq（不再用）。

## 实施（v4 代码已改完）
- 改了 6 个文件，均在 `~/workspace/ios-app/`，已同步到 `~/workspace/ios-push/ios/`（diff 一致）：
  - `Services/LoginService.swift`：网易 unikey + client/login 改走 `interface.music.163.com` + `type=3`（POST 表单）；轮询加 -462/8810/8821 风控码显式处理（给明确提示，不再静默卡死）；新增 `openNeteaseAppForLogin()`（cloudmusic://open?url= 优先，orpheus:// 兜底）；删 `saveQRAndOpenQQ`（相册流程）；新增 `qqWebLoginURL`（xlogin）与 `finishWebLogin(cookies:)`（收 WKWebView 的 Cookie → check_sig → 存会话）；`qqFinishLogin` 收进共用 `qqSaveSession`。
  - `Views/WebLoginView.swift`（新）：WKWebView 打开 QQ 登录页，检测到跳转 login_jump 后读全部 Cookie 交给 LoginService；密码只在 QQ 页内输入，App 不读密码、不注入 JS。
  - `Views/QRLoginView.swift`：删相册按钮；QQ 加“用 QQ 号密码登录”（打开 WebLoginView）；网易加“在网易云 App 里确认登录”。
  - `Views/SettingsView.swift`：版本号改为“iOS 版 v4”（两处）。
  - `Info.plist`：删 NSPhotoLibraryAddUsageDescription 与 mqq；LSApplicationQueriesSchemes 改为 cloudmusic、orpheus。
  - `tools/gen_pbxproj.py` + `JuheMusic-iOS.xcodeproj/project.pbxproj`：WebLoginView.swift 加进源码清单并重跑生成器；5 个分组 path 齐全。
- 本地检查：24 个 Swift 文件中，我改过的 4 个（LoginService、QRLoginView、WebLoginView、SettingsView）括号平衡全过；pbxproj 大括号/圆括号 0/0；24 个文件全在 Sources 相中；无 saveQRAndOpenQQ/mqq/相册残留引用。另有 3 个未动文件（MusicSourceAPI、SessionStore、HomeView）在我的简易扫描器里显示括号不平，但它们是 v3 成功编译过的原样文件，应为扫描器不识别正则/原生字符串所致，不影响。
- 本机无法编译（无 Xcode），需推仓库后看 GitHub Actions 结果。QQ 网页登录、网易 type=3 的 803、网易 cloudmusic:// 唤起，均需用户真机验证。
- QQ SDK 一键登录未做：需用户在 open.qq.com 注册应用拿 appid、配回调，还要引进 TencentOpenAPI SDK；v4 用 WKWebView 网页登录代替，长期可再接 SDK。
