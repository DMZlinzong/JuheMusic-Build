# iOS v2 进展（V2-NOTES.md）

用户要求：一次做完 v1 全部待联调功能，出 v2 IPA。分阶段做，每步写档。
本机 Linux，无 Xcode；编译靠 GitHub Actions。

## 第 1 步：端点核实（进行中，已核实大部分）

### 关键纠正：网易中继地址 v1 写错了
- v1 的 `SourceConfiguration.neteaseRelayBaseURL = https://api.bileizhen.top/api/netease` 是**错的**。
  实测：`GET api.bileizhen.top/api/netease/ncm/song/url` → `{"error":"API 接口不存在"}`。
- 安卓 smali 真实服务器：`https://cm.bileizhen.top/cm/`（`CurrentMusicServer`）。
  实测：`GET cm.bileizhen.top/cm/ncm/song/url?id=28815250&level=standard` → `{"error":"未登录"}`（路由存在，需登录）。
- **v2 改为：`neteaseRelayBaseURL = https://cm.bileizhen.top/cm/`**。

### 网易（中继 cm.bileizhen.top/cm/，实测通过）
| 功能 | v2 路径（相对中继） | 实测结果 | 备注 |
|---|---|---|---|
| 搜索 | `ncm/cloudsearch?keywords=&type=1&limit=` | ✅ 返回 `{"result":{"songs":[...]}}` | 字段：id/name/artists[].name/album.name/duration(ms?)；v1 解码器已能走 `result.songs` |
| 歌词 | `ncm/lyric?id=` | ✅ 返回 `{"lines":[{"t":0,"txt":"..."}]}` | **结构化歌词**，不是 LRC 文本；v1 解码器不认，需新增 `lines→LRC` 转换（t 为毫秒） |
| 推荐（新歌） | `ncm/personalized/newsong` | ✅ 免登录，`{"result":[{"song":{...}}]}` | 解码器需处理 `result[].song` |
| 推荐（每日/歌单） | `ncm/recommend/songs`、`ncm/recommend/resource` | ❌ `{"error":"未登录"}` | 需登录后才可用；未登录时推荐用 personalized/newsong 兜底 |
| 取播放地址 | `ncm/song/url?id=&level=` | 路由存在，需登录 | **网易播歌必须登录**（中继要求），v1“未登录公开请求能播”是错的 |
| 扫码登录 | `ncmbind/qr/key`（POST 空体） | `{"error":"未登录"}`；GET → `{"error":"未知接口 GET /ncmbind/qr/key"}` | 中继的绑定流未完全摸清；见登录节 |

### 网易登录（直接走 music.163.com，实测部分通过）
- `GET https://music.163.com/api/login/qrcode/unikey?type=1` → ✅ `{"code":200,"unikey":"..."}`。
- `GET /api/login/qrcode/create?key=&qrimg=true`、`/api/login/qrcode/check?key=` → 404“接口未找到”：
  因 create/check 需 **weapi 加密 POST**，不是明文 GET。
- smali 已证实 weapi（`NeteaseCrypto.smali`）：AES/CBC/PKCS5Padding，IV `0102030405060708`，
  预设 key `0CoJUm6Qyw8W8jud`，RSA 公钥 DER（base64 `MIGfMA0G...IDAQAB`，标准 NCM 公钥），
  另有 eapi 常量（`nobody`、`-36cd479b6b5-`）。待做：用 Python 实现 weapi 验证 create/check。
- 备选：若 weapi 验证通过，iOS 侧用 CommonCrypto(AES-CBC)+Security(SecKey RSA) 实现同款加密。

### QQ（实测通过）
| 功能 | v2 路径 | 实测结果 | 备注 |
|---|---|---|---|
| 搜索 | `GET https://c.y.qq.com/soso/fcgi-bin/client_search_cp?w=&format=json&n=&p=` | ✅ `{"code":0,"data":{"song":{"list":[...]}}}` | 字段 songmid/songname/singer[].name/albumname/interval/albummid；**还有 `media_mid`（文件名用）和 `size128/320/flac`**；v1 解码器已能走 `data.song.list`，需补 `media_mid` 进 Song |
| 歌词 | `GET https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=&format=json&g_tk=5381` | ⚠️ 必须带 `Referer: https://y.qq.com/portal/player.html`，否则 `retcode:-1310`；带上后 `retcode:0`，lyric 为 base64 | v1 请求缺 Referer/g_tk，**必须补**；v1 解码器已能解 base64 lyric |
| 取播放地址 | `POST https://u.y.qq.com/cgi-bin/musicu.fcg?format=json&g_tk=5381`，`music.vkey.GetVkey`/`UrlGetVkey` | ⚠️ 未登录时拿不到 purl | 见下 |
| 推荐 | 中继无 QQ 路由（`/qq/search`、`/recommend/new-songs` 均“未知接口”） | 未验证到可用端点 | v2 保持本地快捷搜索兜底（RecommendationsService 已有）；网易推荐用 verified 的 newsong |
| 扫码登录 | ptlogin2（见下） | ✅ ptqrshow 已验证出真二维码 | 见登录节 |

### QQ 取播放地址（musicu.fcg，细节已抠出，匿名拿不到 purl）
- 请求：`POST https://u.y.qq.com/cgi-bin/musicu.fcg?format=json&g_tk=5381`，
  头：`Referer: https://y.qq.com/`、`User-Agent: QQMusic 2005000982(android 15) (Phone)`（smali 核实）、
  Cookie（登录后带会话）。
- 体：`{"comm":{ct:24,cv:"0",format:"json",inCharset:"utf-8",outCharset:"utf-8",notice:0,platform:"yqq.json",needNewCode:1,uin:"0",chid:"10003505",QIMEI:"abcdef1234567890abcdef1234567890",OpenUDID,os_ver:"15",phonetype:"MI 6",devicelevel:"29",newdevicelevel:"29",rom:"xiaomi/..."},`  
  `"req_0":{"module":"music.vkey.GetVkey","method":"UrlGetVkey","param":{"uin":"0","filename":"<prefix><songmid><mediaMid>.<ext>","guid":"<32位hex>","songmid":["..."],"songtype":[0],"ctx":0}}}`。
- 文件名：`QqMusicStreamQuality.filename(songMid, mediaMid) = prefix + songMid + mediaMid + "." + format`；
  档位（smali）：standard→C400(.m4a)/M500(.mp3)，exhigh→C600，另有 M800、F000(.flac)。
- 实测：匿名（uin=0、无 Cookie）时 `CgiGetVkey` 返回 code 0 但 `purl` 为空；
  `UrlGetVkey` 带 filename 时返回 `10006`。结论：**QQ 播歌大概率也要登录态**（与网易一致），
  v2 按 smali 原样实现 + 登录后带 Cookie/uin/skey，登录前走 v1 的回退链；真机登录后验证 purl。
- 响应包法（v1 解码器已对）：`req_0.data.sip[0] + midurlinfo[0].purl`。

### QQ 扫码登录（ptlogin2，smali 已核实参数）
- 取码：`GET https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=<随机>` →
  实测返回 111×111 PNG 二维码 + `qrsig` cookie。✅
- 下一步：算 `ptqrtoken = hash33(qrsig)`，轮询 `https://ssl.ptlogin2.qq.com/ptqrlogin?...`（参数待从
  `QqDirectMusicClient.smali` 抠），成功后跟 `ptuiCB` 里的跳转 URL → `check_sig` → 拿 skey/uin。
- appid `716027609` 已在 smali 两处核实。

## 第 2 步：登录实现（待开始）
- 网易：weapi 扫码（unikey→create→check→存 MUSIC_U cookie 到 Keychain）。
- QQ：ptlogin2 扫码（ptqrshow→ptqrlogin→check_sig→存 skey/uin 到 Keychain）。
- 登录后：网易请求带 Cookie（中继要求登录才给 song/url）；QQ 请求带登录态。
- 未登录/登录失败：继续走公开请求（搜索、歌词、新歌推荐可用；网易播歌与每日推荐不可用，要如实提示，不崩不卡）。

## 第 3 步：版本号 + 检查（待开始）
- 设置页顶部改为“iOS 版 v2”；两份本地源码（`~/workspace/ios-app/` 与 `~/workspace/ios-push/ios/`）保持一致；
  括号平衡、pbxproj 清单、引用完整检查。

## 第 4 步：推送 + 编译 + 取 IPA（需 parent 派浏览器任务；本 subagent 无浏览器）
- 仓库 `DMZlinzong/JuheMusic-Build`（私有），main，`ios/`；推改动 → Actions `Build iOS IPA (unsigned)` →
  取 Artifact → 验 SHA/结构 → 放 `~/workspace/your_files/JuheMusic-iOS-v2-unsigned.ipa`。

## 明确不做
汽水音乐、听歌识曲、AI 母带/USB 引擎、MD5 校验、正式图标、改包名（保持 `com.example.juhemusic.ios`）、桌面名保持“聚合音乐”。

## 补充：登录核实结果（2026-11-27 02:50 前后）
### QQ ptlogin2（参数已全部从 smali 抠出）
- 取码：`GET https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=<随机>` → 111×111 PNG + `qrsig` cookie ✅
- token：`hash33(qrsig)`：h=0；逐字符 `h=(h<<5)+h+c`；返回 `h & 0x7fffffff`（smali 核实）。
- 轮询：`GET https://ssl.ptlogin2.qq.com/ptqrlogin?u1=https://graph.qq.com/oauth2.0/login_jump&ptqrtoken=&ptredirect=0&h=1&t=1&g=1&from_ui=1&ptlang=2052&action=0-0-<毫秒时间戳>&js_ver=20102616&js_type=1&pt_uistyle=40&aid=716027609&daid=383&pt_3rd_aid=100497308&has_onekey=1`，
  头 `Referer: https://xui.ptlogin2.qq.com/`、`User-Agent: QQMusic 2005000982(android 15) (Phone)`，带 qrsig Cookie。
  响应 `ptuiCB('66'|'67'|'0'|'65',...)`：66 等待扫码、67 已扫待确认、0 成功（第 3 参数是跳转 URL）、65/68 过期失效。
  ⚠️ 本机实测轮询返回 403（TAPISIX 网关），ptqrshow 正常；可能本机出口 IP 被网关拦，真机待验证。
- 成功后：跟跳转 URL → `https://ssl.ptlogin2.graph.qq.com/check_sig?uin=&pttype=1&service=ptqrlogin&nodirect=0`，
  收 Cookie（skey/uin 等）作会话凭证；`MusicSession.accountID = uin`。
### 网易中继扫码（安卓 App 原样）
- `POST cm/ncmbind/qr/key`（空体）→ `{"key": "..."}`；二维码内容 `https://music.163.com/login?codekey=<key>`（本地生成）；
  轮询 `GET cm/ncmbind/qr/check?key=<key>` → `{"code": 800|801|802|803, "profile": {uid, nickname, avatar}}`，
  803 成功；成功时收响应 Set-Cookie 作凭证。
- ⚠️ 中继 qr/key 在本机一律返回 `{"error":"未登录"}`（空体/JSON 体/换 UA/带 Cookie 均如此），原因未定位
  （可能中继要求先有开发者后端会话）。实现按安卓 App 原样调用，真机验证；若真机也失败，再查中继会话前置条件。
- 直连 music.163.com 的 client/login 参数未调通（weapi/eapi 均“参数错误”），不做备选。
### QQ 取播放地址结论
- musicu.fcg（`music.vkey.GetVkey`/`UrlGetVkey`，filename=`prefix+songMid+mediaMid+.ext`，档位 standard→C400(.m4a)/M500(.mp3)、exhigh→C600、另有 M800/F000）：
  匿名时 `CgiGetVkey` 返回 code 0 但 purl 为空；`UrlGetVkey` 带 filename 返回 10006。
  结论：QQ 播歌大概率也要登录态；v2 按 smali 原样实现 + 登录后带 Cookie/uin/skey，登录前走回退链；真机登录后验证 purl。

## 第 2 步：登录实现（已完成，2026-11-27 03:xx）
- 新文件 `Services/LoginService.swift`：QQ ptlogin2 全流程（ptqrshow 取 PNG 码 + qrsig → hash33 → ptqrlogin 轮询 2s/次、90 次上限 → 成功后跟跳转 + check_sig 收 Cookie 存会话）与网易中继 ncmbind 全流程（POST qr/key → 本地 CoreImage 生成二维码 → 轮询 qr/check 2s/次 → 803 成功收 Set-Cookie 存会话）。Cookie 罐：URLSessionDelegate 收沿途所有 Set-Cookie（重定向 + 最终响应双通道收，防止时序漏收）。轮询可取消；失败只置状态不崩。
- 新文件 `Views/QRLoginView.swift`：登录弹窗（二维码 + 状态文案 + 取消；过期/失败可重生成；成功 0.8s 后自动关闭）。
- `Services/SessionStore.swift`：`MusicSession` 加可选 `displayName`（昵称，仅设置页显示；Codable 兼容，旧会话照常读）。
- `Views/SettingsView.swift`：删掉“登录功能待联调”占位弹窗，改成真登录 sheet（点登录 → 按来源起扫码）；登录后显示昵称/账号 + 退出按钮；版本号 “iOS 版 v1” → “iOS 版 v2”（顶部 + 关于两处）。
- 登录后播放/下载带登录态：AudioSourceResolver / DownloadService 本来就把 `sessionStore.session(for:)` 传进解析链，不用改；Cookie 头由 `SourceEndpoints.get` 与 `qqResolveRequest` 从 session.credential 拼。
- README §音源请求核对清单已更新为 v2 已核实版（含三条“真机验证前仍未知”）；README 功能清单改名 v2、登录行改为“已实现（真机待验）”；STATUS.md 占位表同步更新（23 个 Swift 文件）。

## 第 3 步：版本号 + 静态检查（已完成）
- 版本号：SettingsView 两处 “iOS 版 v2”。
- `tools/gen_pbxproj.py` 加进 LoginService.swift / QRLoginView.swift，重跑生成 pbxproj（23 个源文件全在清单里，pbxproj 括号平衡）。
- 静态检查：23 个 Swift 文件括号平衡（先去字符串再去注释的正确顺序统计）全部通过；`ios-app/` 与 `ios-push/ios/` 已 rsync 同步，diff 一致（源码 + pbxproj + README/STATUS/V2-NOTES）。
- 待推文件（相对仓库根 `ios/`）：JuheMusic-iOS/Services/MusicSourceAPI.swift、Song.swift、SessionStore.swift、LoginService.swift（新）、Views/QRLoginView.swift（新）、Views/SettingsView.swift、JuheMusic-iOS.xcodeproj/project.pbxproj、README.md、STATUS.md、V2-NOTES.md；另 tools/gen_pbxproj.py（仓库里有 tools/ 目录时一并推）。

## 第 4 步：推送 + 编译 + 取 IPA（待 parent 派浏览器任务）
- 原因：本 subagent 无 live browser；GitHub connector 写权限 403。按之前 4 次 Swift 修复的老办法：cloud 浏览器（Environment 1，已登录 DMZlinzong）在 GitHub 网页上逐文件编辑推送，仓库 `DMZlinzong/JuheMusic-Build`（私有），main，`ios/` 目录。
- 推完等 Actions `Build iOS IPA (unsigned)` 变绿（失败时按规矩自己查报错行修好再推，不要叫用户翻日志）；取 Artifact zip 核对 SHA，解压出 .ipa 验结构，放 `~/workspace/your_files/JuheMusic-iOS-v2-unsigned.ipa`。
