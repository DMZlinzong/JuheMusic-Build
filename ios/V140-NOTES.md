# v140 汽水音乐第四平台

用户 2026-12-15 22:49 定版：「ios版本也按照安卓版本加上汽水音乐」。
基于 ios-v139（d8cd896）新分支 ios-v140，默认分支不动，标签 v140。

## 协议出处

只取协议事实、Swift 独立实现，未抄代码：

- xTreeRoot/mygo-music-soda（MIT）：汽水 App 扫专用码登录、收藏写路、
  /luna/track 取流，作者有实测记录。
- guowenye/qishui-api（MIT）：PC 接口形状互证。
- guohuiyuan/music-lib（AGPL）：只看协议事实，不抄代码。
- 520Qiuyu/qishui-decrypt-tool（无许可证声明）：仅 README 互证解密形状。
- 安卓本家 bridge.soda 与 SODA-PROTOCOL.md 为口径基准（安卓真机已通）。

`aid=386088`；主机 api.qishui.com（账号/PC）、beta-luna.douyin.com
（公开兜底）、bff-pc.qishui.com（扫码入口）。所有 ID 按 String
（>2^53，JSON 解析前 16 位以上裸整数加引号防精度丢失）。

## 施工口径

1. **扫码登录**（SodaLoginView）：设置页账号行（allCases 自动出汽水行）
   → 干净居中大二维码浮窗。隐藏 WKWebView（1px 保持 attached）以
   baseURL https://api.qishui.com/ 加载自备 HTML 走官方 SDK 路线：
   device_register 先行持久化（失败中止出码）→ 清汽水域 cookie →
   sdk-glue 1.0.0.36 防御探测初始化 → biz_trace_id/portrait/
   account_sdk_source_info（环境 JSON 逐字节 XOR 5 转 hex）→
   ttwid check/register → get_qrcode → 二维码内容
   `https://bff-pc.qishui.com/light/invoke/scan_login?token=<扫码票据>&os=Windows&computer_name=MB%20iOS`
   （扫码票据取 qrcode_index_url 的 token，与轮询票据 data.token 不同）
   → **3 秒轮询** check_qrconnect，总期限 210 秒。
   confirmed 后从 httpCookieStore 收割 qishui 域 cookie（无会话且有
   redirect_url 则 WebView 跟随复查），剔除 passport_csrf_* 后
   /luna/pc/me 校验 id 非空才落盘（provider=sodaqr，会话 cookie 串
   存 Keychain）。保存二维码到相册按钮供同机扫码。退出二次确认
   （既有 pendingLogout 通用），退出汽水清过期标记。
2. **过期**：无本地时间过期、无续期/登出接口；业务码 1000016 标
   expired，设置页红字「已过期，点此登录」；业务响应 Set-Cookie
   轮换合并进存量会话。
3. **收藏同步**：homeFeed/likedOnlyFeed 加 sq 槽（会话内部取，
   签名不变），全部喜欢四列合并、首数计入、英雄区分项加汽水；
   失败回退 lastGood，未登录占位行。我的歌单分页 → type==1
   我喜欢单 → 歌单详情 PC 私密路、失败非 1000016 兜底公开路；
   无真实收藏时间，按 now-i 秒重打保序。指纹槽 sq（SodaClient 内
   30 秒节流，快轮询 2 秒一 tick 不打爆接口，变化最迟 30 秒探到）。
   accountKey 含汽水槽，登录/退出/换号作废缓存。
4. **红心收藏/取消**：POST /luna/pc/me/collection/media（带
   scene:""）/ /delete（无 scene），PC 公共 query + X-SS-STUB
   （MD5 大写 hex）；写失败不自动重放；写后全量复查我喜欢列表，
   对不上/复查失败抛「未确认」不回滚。
5. **搜索四列**：网易/QQ/酷狗/汽水各一列（searchSourceOrder 加
   .qishui）；汽水搜索 PC Web 免签路，有会话带 cookie；searchAll
   cursor 偏移步进、上限 10 页、空/短页收口。
6. **推荐四按钮**：网易云/QQ音乐/酷狗/汽水，点汽水一页出每日推荐
   （feed/song-tab，需登录）+ 推荐歌单（discover，空才 discover/mix
   兜底）；点歌单拉歌 PC 私密路→公开路兜底。未登录/失败不占位，
   视图层空态（同酷狗口径）。
7. **播放/下载/歌词/封面**：取流 /luna/track（有 cookie）→
   seo_track 兜底；video_model/play_info_list/url_player_info
   三形态解析，选流码率优先。明文回远程 URL；加密整文件下载
   （主/备 URL、仅 200、上限 256MB）解密进 Caches/soda-audio
   （上限 200MB 删最旧）回本地 file + isFromCache=true；
   AudioSourceResolver 守卫放行 isRemote || isFromCache（否则
   播放/下载都跳过解密源）。歌词随取流 lyric.content 逐字转 LRC，
   内存缓存 + 未命中 10 分钟。封面图片对象拼 https。
8. **解密**：spade → padding=(b0^b1^b2)-48、plain 逐字节还原 →
   skip=base36(plain[0])、32 位 hex → 16 字节 AES-128 key；
   CENC AES-CTR（CommonCrypto CCCryptorCreateWithMode kCCModeCTR）
   逐 sample 独立计数器、subsample 明文段不消耗 keystream、
   enca 改回 frma/mp4a、含 dfLa 抽裸 FLAC。
9. **探针**：sq-auth/sq-liked/sq-login 三行，默认隐藏、点版本号
   唤出（同 kg 口径），只记事件/码/首数，不记 cookie/token 值。
10. **旧退役清理撤销**：MusicSource 新增 case qishui="qishui"
    （与安卓 sourceKey 一致）；SessionStore.removeRetiredAccountData
    整段删除（留着每次冷启动删新汽水会话）；
    LegacyMusicMigration.isRetiredSong 改恒 false（存量汽水歌复活）。
    汽水 defaults 键用 juhe.sq.*，避开旧 juhe.qishui. 前缀。
11. estimateSortMarker 酷狗下标修正：lists 现四列，酷狗 2、汽水 3
    （此前传 3 在三列时越界恒空标记；四列后传 3 会读到汽水列，
    故一并修正，非顺手改口径）。

## 真值表

轮询退避（安卓真机「请求太频繁」教训）：

| 轮询结果 | 动作 |
|---|---|
| 正常未扫/已扫 | 3 秒后下一轮 |
| code=7 限流 | 退避 min(60s, 15s×2^(n-1))，不重取码，期限顺延（最多 +240s） |
| 网络异常 | 退避 min(30s, 5s×2^(n-1))，不重取码，期限顺延（最多 +240s） |
| code=2046 / verify | 停轮询，提示先在汽水 App 内完成验证 |
| code=2 / expired | 判二维码过期，提示重新获取 |
| confirmed | 收割 cookie；无会话跟随 redirect_url；JS 再轮询至第 6 次给 cookie 落地 |
| 超 210 秒（+退避顺延） | 判超时过期，提示重新获取 |

试听判定：streamMs+2000 < trackMs → 明确报错「仅返回试听片段」，
不换流；任一时长 ≤0 不判试听。

收藏写复查：

| 写结果 | 复查 | 期望 |
|---|---|---|
| 明确失败（业务码≠0） | 不查 | 抛错，调用方回滚爱心 |
| 成功 | 成员状态 == desired | 确认成功 |
| 成功 | ≠ desired / 复查失败 | 抛「未确认」不回滚，稍后自动核对 |

过期：业务码 1000016 → 标 expired + 设置页红字；重新登录成功清标记；
退出清标记。requireCookie 见 expiredFlag 直接抛过期，不发请求。

## 假设边界（未真机实证）

- **扫码过风控未真机实证**：隐藏 WKWebView 官方 SDK 路线在 iOS 上
  能否顺利出码/过 ttwid/sdk-glue 风控、confirmed 后 cookie 是否
  落地 httpCookieStore，均待真机一轮定音。纯 HTTP 裸调曾撞
  4031/2156/错误码 7（mygo 记录），故走 WebView 路线。
- **解密形状未真机实证**：spade 还原与 CENC 解密照安卓独立实现，
  iOS 上加密歌整曲播放/下载待真机验（探针 sq-auth 记
  source decrypted ok / preview only / 失败码）。
- **searchAll 游标未实证**：响应侧游标形状未确认，按 cursor 数字
  偏移步进试探，空/短页收口；若服务端不认偏移，展开列表只回
  第一页量级，不报错。
- 推荐 discover/feed 响应形状照安卓解析，空结果走空态不报错，
  真机看 sq-auth daily/reco ok count。
- 指纹 30 秒节流：外部（汽水 App 内）收藏变化最迟约 30 秒 +
  一 tick 被探到，非即时。

## 离线验证

- 改动文件括号 {}()[] 计数与基线同级（MusicSourceAPI 基线本身
  差 2 花括号/3 方括号，为字符串内字符；SodaClient 差 1 花括号
  为大整数正则字符串内 `}`）。
- 穷举 switch 全加 .qishui case（13 处 grep 核对：displayName、
  ownerKey、startLogin、searchAll、resolveDiagnostic、
  firstSeenStampKey、setFavoriteBody、playlistSongsImpl、
  SourceEndpoints 四路、platformButtonTitle）。
- 残留 grep：v139 标签已改 v140；removeRetiredAccountData 已删；
  isRetiredSong 恒 false；pbxproj 两新文件四处登记齐全
  （PBXBuildFile/PBXFileReference/group children/Sources，
  grep 计数 8）。
- 本机 Linux 无 iOS SDK，未做编译验证；构建由父 agent 触发。

## 真机验收（一轮）

盖装 v140：设置页标签 v140、账号行出现汽水音乐；点登录出干净
居中二维码，汽水 App 扫码确认后登录成功显昵称（同机可存相册
选图）；全部喜欢含汽水首数、英雄区分项四平台；搜索四列汽水出
结果、展开汽水列；推荐页四按钮点汽水出每日推荐+推荐歌单、点
歌单出歌；播汽水收藏歌（加密歌解密能播整曲）、下载一首、歌词、
封面出图；红心收藏/取消一首并在汽水 App 核对；探针默认隐藏、
点版本号唤出 sq- 三行；冷启动汽水登录态保持；回归三平台搜索/
推荐/播放/单曲循环/背景。
