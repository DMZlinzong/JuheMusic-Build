# iOS v5 登录修复笔记

## 2026-11-27 09:07 接手
v4 真机反馈：QQ 扫码仍跳安卓下载页；网易点了“在网易云 App 里确认登录”，网易云 App 打开了但没跳到登录/确认页。用户明确要求：**网易云和 QQ 音乐都要能直接跳转到对应应用的登录页进行登录**。另：截图显示网易报风控提示（v4 的 -462/8821 显式提示已生效）；用户常挂 VPN，风控可能与网络有关——按用户要求先放一边，主任务是两条跳转。

## 诊断 1：网易 cloudmusic:// 为什么只开 App 不进登录页——已定位 ✅（根因：内层 URL 没编码，歧义）
- v4 写法：`loginURLString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)` 再拼 `cloudmusic://open?url=<encoded>`。
- 查实：`.urlQueryAllowed`（`URLQueryAllowedCharacterSet`）**不编码 `?`、`=`、`&`、`/`、`:`**（codegenes.net 表格）。所以内层 `https://music.163.com/login?codekey=xxx` 里的 `?codekey=` 原样留了下来，最终 URL 是 `cloudmusic://open?url=https://music.163.com/login?codekey=xxx`——整条 URL 里有两个 `?`。
- 本机 Python 实测两种解析：
  - 规范解析（urllib parse_qs）：`url` = `https://music.163.com/login?codekey=ABC123`，完整。
  - 粗暴按 `?` 切分：`['cloudmusic://open', 'url=https://music.163.com/login', 'codekey=ABC123']`——**codekey 丢了**，网易只拿到 `https://music.163.com/login`（无 codekey），进不了确认页；或解析失败直接只开 App 首页。与用户症状（App 打开了，没跳登录页）一致。
- 修法：用 `URLComponents` + `URLQueryItem(name: "url", value: loginURLString)` 组装，内层 URL 被完整 percent-encode（`https%3A%2F%2Fmusic.163.com%2Flogin%3Fcodekey%3Dxxx`），整条 URL 只有一个 `?`，任何解析方式都不会丢 codekey。这是 RFC 3986 下把 URL 当查询参数值的正确做法。
- 另查实（本机 curl 取 music.163.com 的 apple-app-site-association，200）：Universal Link 只覆盖 `/m/applink`、`/m/applink/emptydl`，`/login` **不在**覆盖内，直接 open 登录链接只会进 Safari。所以 Universal Link 这条路是死的，cloudmusic:// 是唯一进 App 的路。
- orpheus:// 无登录路径：安卓 smali 里只有 `orpheus://`、`orpheus://effect`、`orpheus://nm/voicelist/detail?id=`、`orpheus://songrcmd`；公开清单只有 song/playlist/recognize。不能用于登录。
- 兜底：再加一个“在 Safari 里打开登录页”按钮——登录链接本身是真实网页，在 Safari 里确认同样能走通轮询进 803（确认只认 key，不认在哪确认的；若 Safari 里没登网易，需先登一下）。

## 诊断 2：QQ 直达登录页——已定位 ✅（公开深链：mqqapi://forward/url，用 Base64 传登录链接）
- 先排除的路：
  - `qqmusic://` 公开清单里没有登录路径，只有 playSonglist、myTab、today、recognize、resumeSong。**没有能直达 QQ 音乐登录页的 qqmusic:// 路径**。
  - 直接 open(txz 链接)：已证实只会进下载页（txz.qq.com 无 Universal Link；本机 curl 跟随跳转最终落到 im.qq.com/mobileqq/ 下载页）。不做。
  - 相册扫码：已被 QQ 安全策略堵死（v3 教训）。不做。
  - 用 QQ 扫一扫扫码：`mqqapi://qrcode/scan_qrcode` 能打开 QQ 扫一扫，但码在同一台手机上，摄像头扫不到。不做。
- 找到的路（有依据）：**`mqqapi://forward/url`，在 QQ 内置浏览器里打开一个链接**。
  - 依据：腾讯云开发者社区《QQ 的一些 Scheme 接口》——“内部新窗打开：`mqqapi://forward/url?version=1&src_type=web&url_prefix=[baseurl]`”；腾讯 Bugly 文章与实操例子——`window.location.href = 'mqqapi://forward/url?url_prefix=' + btoa(targetHref) + '&version=1&src_type=web'`，且有完整实例：`url_prefix=aHR0cHM6Ly9tcXEudGVucGF5LmNvbS92Mi9oeWJyaWQvd3d3L21vYmlsZV9xcS9wYXltZW50L2luZGV4LnNodG1sP193dj0xMDI3JmZyb209MTMmX3ZhY2Y9cXc=` 经 Base64 解码正是 `https://mqq.tenpay.com/v2/hybrid/www/mobile_qq/payment/index.shtml?_wv=1027&from=13&_vacf=qw`，文章明确说“这个格式是对于QQ可以打开的网址大多都适用”。
  - 关键点：`url_prefix` 传的是 **Base64 编码后的完整 URL**（`btoa()`），不是 percent-encode。
  - 做法：把本次登录的 txz 链接（二维码编码的那个 `http://txz.qq.com/p?k=...&f=716027609`）Base64 后，经 `mqqapi://forward/url?url_prefix=<base64>&version=1&src_type=web` 在 QQ 内置浏览器里打开。QQ 内置浏览器里打开登录链接，应显示本次登录的确认页（用户在 QQ 里已登录），点确认后轮询进成功；轮询继续跑。
  - 风险（未验证，需真机验证）：txz 链接在 QQ 内置浏览器里是否显示确认页、还是仍跳下载页，本机无法验证（curl 只能看到无有效 key 时重定向到下载页；真实 key 的行为需真机）。若真机仍跳下载页，下一步只能走 QQ SDK（见诊断 3）。
- txz 链接怎么来：代码里只有二维码 PNG 图和 qrsig，没有 txz 链接字符串。做法：用系统 CoreImage 的 `CIDetector`（`CIDetectorTypeQRCode`）在 App 内解码当前二维码图，取出 txz 链接字符串；解码失败则提示用户改用 QQ 号密码登录（WKWebView 保底）。
- Info.plist 需加 `mqqapi`、`mqq` 到 LSApplicationQueriesSchemes（供 canOpenURL 判断）。

## 诊断 3：QQ SDK 一键登录——未做（需用户在 open.qq.com 注册 + 引 SDK，v5 做不了）
- 正统做法（华为开发者文档、react-native-qq-new README、阿里云 iOS FAQ 三处一致）：① 在 open.qq.com 注册开发者、建应用，拿 appid；② 工程引入 TencentOpenAPI SDK（CocoaPods 或手动引 framework）；③ Info.plist 的 URL Types 加 `tencent<appid>`（如 `tencent1104903684`）；④ LSApplicationQueriesSchemes 加 mqq、mqqapi、tim、mqqopensdkapiV2 等；⑤ 代码里设 appid、加 `application:openURL:` 回调、调登录 API。
- v5 不做：没有 appid（需用户注册），且 SDK 引入要改构建（CocoaPods/SPM + GitHub Actions 工作流），本机无法验证。已在代码里留接入点（`QQSDKLogin` 占位说明 + TODO，见实施），WKWebView 网页登录继续作保底。
- WKWebView 保底的小修（有依据，Arris 项目真机结论）：QQ 互联登录会用 `window.open` 弹新窗口，WKWebView 默认不支持多窗口会丢请求——给 WebLoginView 加 `WKUIDelegate`，弹窗 URL 在同一个 WebView 里打开。另：移动版 H5 可能没有登录入口（桌面 UA 才有“登录”），xlogin 页本身就是登录页，暂不动 UA。

## 风控提示（先放一边，记一笔）
- 用户截图里 v4 的 -462/8821 显式提示已生效（“网易要求完成验证，请换个网络重试，或改用账号登录”）。用户常挂 VPN，风控可能与出口 IP 有关；若跳转修好后仍报风控，可让用户关 VPN 再试，或改用账号登录。v5 不动这块。

## 实施（v5 代码已改完）
改了 5 个文件，均在 `~/workspace/ios-app/`，已同步到 `~/workspace/ios-push/ios/`（diff 一致；无新增 Swift 文件，pbxproj 未动）：
- `Services/LoginService.swift`：
  - 网易 `openNeteaseAppForLogin()`：改用 `URLComponents` + `URLQueryItem(name: "url", value:)` 组装 `cloudmusic://open?url=`，内层登录链接完整 percent-encode；orpheus:// 兜底保留。
  - 新增 `openNeteaseLoginInSafari()`：在 Safari 里打开登录确认页（兜底；确认只认 key）。
  - 新增 `openQQAppForLogin()`：用 CIDetector 解码当前二维码图取出 txz 登录链接，Base64 后经 `mqqapi://forward/url?url_prefix=<base64>&version=1&src_type=web` 在 QQ 内置浏览器里打开；解码失败或没装 QQ 时提示改用 QQ 号密码登录。
  - 新增 `decodeQRCode(from:)`（CIDetector 解二维码）；新增 `import CoreImage`。
  - 新增 QQ SDK 接入点注释（`QQSDKLogin` 预留说明：open.qq.com 注册拿 appid → 引 TencentOpenAPI SDK → 加 `tencent<appid>` Scheme 与 LSApplicationQueriesSchemes → 接 openURL 回调 → 调 authorize；v5 未做）。
- `Views/QRLoginView.swift`：QQ 改两按钮——“打开 QQ App 登录”（主按钮，mqqapi 直跳）+“用 QQ 号密码登录”（WKWebView 保底）；网易改两按钮——“打开网易云 App 确认登录”（主按钮，修好编码的 cloudmusic://）+“在 Safari 里打开登录页”（兜底）；提示文案同步改清楚。
- `Views/WebLoginView.swift`：Coordinator 加 `WKUIDelegate`，`window.open` 弹窗 URL 在同一个 WebView 里打开（QQ 互联登录会弹新窗口，默认会丢请求）。
- `Info.plist`：LSApplicationQueriesSchemes 加 `mqqapi`、`mqq`（cloudmusic、orpheus 保留）。
- `Views/SettingsView.swift`：版本号改为“iOS 版 v5”（两处）。
- 本地检查：改过的 4 个 Swift 文件括号平衡全过（0/0/0，无正则字面量干扰）；24 个 Swift 文件全在 Sources 相中；pbxproj 5 个分组 path 齐全、大括号/圆括号 0/0；旧 `.urlQueryAllowed` 拼法已无代码引用（仅注释里提及 v4 教训）。
- 本机无法编译（无 Xcode），需推仓库后看 GitHub Actions 结果。QQ 的 mqqapi 内置浏览器是否显示确认页、网易修好编码的 cloudmusic:// 是否进确认页，均需用户真机验证；若 QQ 的 mqqapi 仍跳下载页，下一步只能走 QQ SDK（需用户先去 open.qq.com 注册应用拿 appid）。
