# V126 NOTES —— 酷狗续期 + 缓存去重/上限 + 播放页平台来源

基线：提交 23aeba49（iOS v125.1，汽水已删，只剩网易云/QQ/酷狗）。
分支 ios-v126，不动默认分支 v116 线。用户 2026-12-14 授权使用该源码。

## 一、酷狗掉线（主修）

症状实证（用户截图 2026-12-14 09:29）：设置页酷狗账号在（昵称+退出），
首页全部喜欢网易 980 + QQ 1,122 + 酷狗 0 首；收藏/播放报登录过期。
离线确认：125.1 KugouClient 无任何 token 续期逻辑。

取证交叉：
- 安卓线 V18.14 笔记（~/workspace/apk-work/juhe-phone/V1814-NOTES.md §三）：
  死 token 调 authed 端点网关回 `{"status":0,"error_code":20010}` 无文案；
  续期按 KuGouMusicApi login_token.js 静默刷新一次、重试原请求、30 秒抑制窗、
  kg-auth 诊断链；伪造 token 探针失败码恒 20018，成功路径待真过期实测。
- KuGouMusicApi 公开源码（MakcRe/KuGouMusicApi，module/login_token.js +
  util/crypto.js + util/request.js + util/helper.js + util/config.json）逐项复刻：
  POST login.user.kugou.com/v5/login_by_token（https）；
  p3=AES-256-CBC/PKCS7 hex，key=90b8382a1bb4ccdcf063102053fd75b8、
  iv=f063102053fd75b8，明文 {clienttime 秒, token}；
  params=随机 16 位 tempKey，key=md5(tempKey)[0:32]、iv=key 后 16 位，
  加密 {}；pk=RSA 裸 modPow（标准版公钥模数、e=65537、明文
  {clienttime_ms,key:tempKey} 左对齐零填充 128 字节）；
  body={dfid,p3,plat:1,t1:0,t2:0,t3:"MCwwLDAsMCwwLDAsMCwwLDA=",pk,params,
  userid,clienttime_ms}；查询参数 dfid/mid/uuid="-"/appid=1005/
  clientver=20489/clienttime/token/userid，signature=
  MD5(androidSalt + 排序 k=v 拼接 + body + androidSalt)，
  androidSalt=OIlwieks28dk2k092lksi2UIkp（KugouClient 常量区既有）。
  回包 status=1 时 data.secu_params 以 tempKey 派生密钥 AES 解密取
  {token,userid}，无 secu_params 退 data.token。

落位（KugouClient.swift）：
- 新增 KugouError.tokenExpired；h5GatewayRequest/h5GatewayWriteRequest
  识别 status=0+error_code=20010 抛 tokenExpired（不再报「网关返回失败」）。
- 新增 refreshTokenOnce(auth:session:)：守卫真值表见下；成功新 token
  经 SessionStore 落盘（kugouToken 直存 + credential 串 token 原位替换），
  回新 auth；失败回 nil。探针 lastTokenRefreshProbe 粘性落盘
  （juhe.kugou.lastTokenRefreshProbe），事件同时写 lastCollectionProbe
  借现有「酷狗 我喜欢」诊断行露出；只记事件/码，不记 token 值。
- 收藏拉取 likedSongs、指纹 likedFingerprint、收藏写 setCollected、
  播放取址 resolvePlayURL（三路任一回 20010，或带 token 时登录受限）
  四路均：遇 tokenExpired → 续期一次 → 原路重试一次 →
  续不上/重试再过期抛 authRequired「酷狗登录已过期，请重新登录酷狗音乐」，
  不静默回 0 首。

守卫真值表（先表后码，防安卓 v18.40 写反重蹈）：
| token | userid | 距上次续期 | 期望 |
|---|---|---|---|
| 空 | 任意 | 任意 | 不续，探针 notoken |
| 非空 | 空或 "0" | 任意 | 不续，探针 notoken |
| 非空 | 有效 | <30 秒 | 不续，探针 suppressed |
| 非空 | 有效 | 无记录或 ≥30 秒 | 续一次 |
| 续期回 status=1 且新 token 非空 | | | 落盘 + 重试一次 |
| 续期回 status=1 但新 token 空 | | | badresp，不重试 |
| 续期回 status≠1 | | | fail code=<error_code>，不重试 |
播放真值表：带 token 且见 20010 → 过期续期；带 token 且登录受限
（非会员）→ 过期续期；游客登录受限 → authRequired 不续；
会员受限 → vipRequired 不续。

诚实边界（仍是假设）：续期成功路径未经真实过期 token 端到端验证
（安卓线同样待真过期实测；伪造 token 恒回 20018 无法离线区分）。
真机验收：酷狗先别重新登录，直接盖装 v126 同步，看酷狗收藏能否
自己续回来（0 首 → 恢复计数）；诊断行应见 kg-auth expired →
refresh ok。续不上时提示为「酷狗登录已过期，请重新登录酷狗音乐」，
探针在首页诊断「酷狗 我喜欢」行尾（kg-auth …）。

离线验证：RSA 大整数 modMul/modPow 实现以 Python 转写同算法对拍
pow(m,65537,n) 一致；AES 参数与 JS 原义逐项核对。

## 二、去下载重复缓存 + 缓存上限 10 MB

- DownloadService 下载成功后删 storeDownloadedFile 复制调用；
  AudioSourceResolver/PlaybackCache 的 storeDownloadedFile 两定义删除
  （全仓 grep 残留 0）。离线播放走 downloadedFile(for:) 直读下载目录。
- PlaybackCache.purgeLegacyDuplicatesOnce()：首启一次性清
  Caches/JuheMusicAudio（UserDefaults 标记，枚举失败不置位重试），
  不动 Documents 下载目录。
- PlaybackCache.enforceCacheLimit()：上限 10*1024*1024，超限按
  修改时间最旧先删回上限内，只动缓存目录。
- JuheMusicApp.init() 在 resolver 创建前依次调用两者。

## 三、播放页平台来源

- PlayerView 全屏头部歌手下加平台小字（caption、白 50%）；
  MiniPlayerBar 副行改「歌手 · 平台」。
- 口径 sourceLabel ?? source.displayName（同首页收藏行），
  只会出现网易云/QQ音乐/酷狗。

## 四、版本与构建

- 设置页标签 v125.1 → v126（全仓 v125 残留 0）。
- workflow 触发分支加 ios-v126；加模拟器竖屏启动截图步
  （continue-on-error，截图作产物回传；冷启动无当前歌曲，
  播放页平台行模拟器验不了，只能真机验，截图只验首页不崩）。
- 汽水残留 grep：仅 Song 旧数据解码与 SessionStore 旧账号清理，
  无功能入口（基线既有，非本版引入）。

## 五、自查（推前执行，结果见构建报告回传）

- storeDownloadedFile 残留 0；v125 标签残留 0。
- 改动文件大括号/圆括号计数平衡。
- 新增/改动函数调用点逐个核签名（refreshTokenOnce、likedSongs(auth:)、
  setCollectedAttempt、resolvePlayURLAttempt、hasExpiredCode、
  purgeLegacyDuplicatesOnce、enforceCacheLimit）。

## 追加复核（研究子任务三处交叉，2026-12-14）
- 安卓续期成功路径至今从未实证（v18.14 形状复刻、v18.40 修守卫后用户
  已重登未验），iOS v126 同级：形状实证、成功待真过期实测。
- 最大未证点：网页收割 token 调 login_by_token 安卓实机曾回 20018
  （只认 app token，V1825-NOTES）；iOS 收割 token 能否续未坐实。
  若回 20018，探针 refresh fail code=20018 一锤定音，只能明示重登。
- https 调 login 域、clientver=20489（KuGouMusicApi config.json 值；
  UA 内 11083 为另一口径）、uuid="-"（request.js 固定值）均待实机验。
- Mineradio 无续期实现，只贡献盐/appid/网关参数形。
- 构建触发：连接器无 workflows 写权限（改 .github/workflows 403），
  workflow 的 ios-v126 触发+模拟器截图步未能推送（本地已改）；
  需在 GitHub Actions 页对 ios-v126 分支手动 Run workflow
  （workflow_dispatch 既有），或给 Muse GitHub App 开 workflows 权限后补推。
