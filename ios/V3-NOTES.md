# iOS v3 登录修复笔记

## 2026-11-27 07:51 接手
上一个 agent 输出超长断了，什么都没改。从头做。

## 诊断 1：网易 qr/key 401“未登录”——已定位 ✅
- 实测：`POST https://cm.bileizhen.top/cm/ncmbind/qr/key` → HTTP 401 `{"error":"未登录"}`；`GET ncmbind/qr/check` 同样 401；`POST ncm/login/qr/key` → “该接口不允许经通用转发调用，请使用对应功能入口”。结论：**中继的 ncmbind 命名空间整体被鉴权挡住，且登录接口不允许走通用 ncm/ 转发**——iOS v2 走中继登录这条路本身就是错的。
- smali 核实：安卓 App 的登录根本不走中继。NeteaseGateway 把 `ncmbind/qr/key` 映射到官方接口 `official("/api/login/qrcode/unikey")`（NeteaseGateway.smali:4306），`ncmbind/qr/check` 映射到 `/api/login/qrcode/client/login`（:3114），直连 music.163.com。中继只负责搜索/歌词等 ncm/*，登录一直是官方直连。
- 官方接口实测（本机 curl，全部不加密、纯 GET 即可）：
  - 取 key：`GET https://music.163.com/api/login/qrcode/unikey?type=1&timestamp=…` → `{"code":200,"unikey":"…"}` ✅
  - 查状态：`GET https://music.163.com/api/login/qrcode/client/login?key=<unikey>&type=1&timestamp=…` → `{"code":801,"message":"等待扫码"}` ✅（801 等扫码；802 已扫待确认 / 803 成功 / 800 过期沿用原有码值处理）
  - 二维码内容不变：`https://music.163.com/login?codekey=<unikey>`。
- 修法：网易登录改走官方 music.163.com 上述两接口，不再调中继 ncmbind。803 成功时沿用原有 captureCookies 收 MUSIC_U 会话。

## 诊断 2：QQ 二维码——已定位 ✅
- 二维码解码（真实 ptqrshow 图，cv2 解出）：`http://txz.qq.com/p?k=ObnMTrRJ9XlHaunYDbtj3WsODd33GB*w&f=716027609`。f=716027609 为 QQ 音乐 appid。
- txz.qq.com **没有有效 AASA**（请求 apple-app-site-association 被 302 到 im.qq.com/mobileqq/ 下载页），不是 Universal Link；即使带 iPhone UA 打开也一样跳 QQ 下载页。结论：**直接 open(txz 链接) 永远只能进下载页**，用户反馈属实，同机直跳不能只 open 链接。
- QQ Music Scheme 是 `qqmusic://`、QQ 是 `mqq://`，但**没有公开的、能带 ptlogin2 key 拉起授权页的 Scheme 路径**；QQ SDK 一键登录要接 TencentOpenAPI + 在 open.qq.com 注册 + `tencent<appid>://` 回调，v3 做不了、也测不了。不编假深链。
- ptqrlogin 本机 curl 返回 HTTP 403（网关挡数据中心 IP），本机无法验证轮询时序；用户约 3 秒就过期，真机原因未完全定死（可能是服务端有效期短，也可能是录屏开始时码已快过期）。
- 修法（两件套，保证见效）：
  1. **二维码过期自动刷新**：过期（65/68）后静默换一张新码继续轮询，最多 6 张（约 18 分钟窗口），不再停在“已过期”让用户点重试；单次轮询失败当网络抖动，连续 5 次才报失败。
  2. **同机登录（真实可行的路）**：扫码页加按钮“在 QQ 里扫码登录”，点后把当前二维码存到相册 + 用 `mqq://` 拉起 QQ，用户在 QQ 扫一扫里选【相册】扫这张图即可，轮询会检测到成功。需 Info.plist 加 `NSPhotoLibraryAddUsageDescription` 与 `LSApplicationQueriesSchemes`（mqq）。

## 实施（v3 代码已改完）
改了 4 个文件，均在 `~/workspace/ios-app/JuheMusic-iOS/`，已同步到 `~/workspace/ios-push/ios/`（diff 一致）：
- `Services/LoginService.swift`：
  - QQ：`qqLoginFlow` 改成外层自动刷新（过期静默换新码，最多 6 张）+ 单次轮询失败容忍（连续 5 次才报失败）；新增 `saveQRAndOpenQQ()`（存当前二维码到相册 + `mqq://` 拉起 QQ）与 `sameDeviceNote` 提示状态。
  - 网易：`neteaseLoginFlow` 改走官方接口（unikey 取 key + client/login 轮询），不再调中继；803 时除 Set-Cookie 外也解析响应体 `cookie` 串，uid 取 `userId`/`uid` 任一，无 profile 但有 MUSIC_U 时 accountID 兜底 "netease"。
- `Views/QRLoginView.swift`：QQ 扫码页加“在 QQ 里扫码登录”按钮 + 同机提示文案 + 保存结果提示；修掉“用微信扫”过时注释。
- `Info.plist`：加 `NSPhotoLibraryAddUsageDescription`、`LSApplicationQueriesSchemes`（mqq）。
- `Views/SettingsView.swift`：版本号改为“iOS 版 v3”（两处）。
- 未新增文件，pbxproj 未动（5 个分组 path 齐全）；23 个 Swift 文件括号平衡全过；provider 标签 "ncmbind" 未动（仅内部标识，不影响接口）。
- 本机无法编译（无 Xcode），需推仓库后看 GitHub Actions 结果；QQ 轮询与网易 803 成功收会话需用户真机验证。

## 诊断 3：中继服务器
- 安卓默认中继是 `https://music.20110208.xyz/cm/`（CurrentMusicServerRouter），另有 ctcehs、geekertao、bileizhen 三个备用；本机只有 bileizhen 能通，其余均超时。iOS 目前写死 bileizhen，搜索/歌词走它没问题，登录不要走中继（见诊断 1）。
