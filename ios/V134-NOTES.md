# v134 施工笔记（2026-12-14）

用户三件拍板/实证一次带全：
1. 搜索页三列并排（网易/QQ/酷狗各一列）——撤销 v113 两排两列
   （安卓小屏排法，用户没定过 iOS 这样排，v133 真机截图实证）。
2. 推荐页「一个平台一个板块」：网易→QQ→酷狗，每板块
   「XX音乐」标题 + 每日推荐（查看全部›）+ 推荐歌单（查看全部›），
   卡片/查看全部/点播与网易 QQ 一致；酷狗未登录/拉取失败不占位不报错。
3. 酷狗播放取址报过期（22:12 真机：refresh ok/kg-liked ok 同刻）——
   H5 口径（1014）拒 app token（1005），与收藏同病，补安卓口径重试。

## 改动

- HomeView：搜索区 HStack 三列（各 maxWidth .infinity、列高 =
  searchColumnsHeight 全高，删 searchRowHeight）；组头分两行
  （平台名 / 播放本列+展开）防窄列溢出；列内行沿用
  SearchSongColumnRow（34 封面+标题两行+歌手一行+红心）。
  推荐浮窗 groups 顺序网易→QQ→酷狗，酷狗有每日/歌单内容才建栏。
- KugouClient：
  - androidGatewayRequest 泛化 router/method（默认 cloudlist/POST，
    既有收藏兜底调用不变）。
  - dailyRecommendSongs：POST /everyday_song_recommend，
    x-router everydayrec.service.kugou.com，platform=android，
    安卓签名（KuGouMusicApi everyday_recommend.js 原样）。
  - recommendedPlaylists：POST /v2/special_recommend，
    x-router specialrec.service.kugou.com，categoryid=0，
    body dataMap + key=signParamsKey(clienttime 秒)
    （top_playlist.js 原样，含 retrun_min/return_special_falg 拼写）。
  - playlistSongs(globalCollectionID)：GET
    /pubsongs/v2/get_other_list_file_nofilt（playlist_track_all.js
    原样），分页 100×10 去重。
  - 三路过期续期一次重试（同 likedSongs）；探针 kg-daily/
    kg-playlists/kg-playlist-songs count= 进 kg-auth 链。
  - playViaAndroid：GET /v5/url 安卓口径（song_url.js 原样：
    page_id/ppage_id 标准版常量、clientver=11430 覆盖、
    key=signKey(hash,mid,userid,1005)、安卓签名）。
    真值表进 resolvePlayURLAttempt 注释：H5 拿到地址不重试；
    H5 鉴权码/登录受限（非会员）安卓重试一次；会员受限/miss
    不重试。探针 play android ok / fail code=。
    下载与播放同走 resolvePlayURL（MusicSourceAPI 唯一入口），
    一并覆盖。
- MusicSourceAPI：homeFeed 加 kgDaily/kgPlaylists 两槽（并发、
  homeAttempt 重试、homeLastGood 回退同网易/QQ）；组装每日/
  歌单区在网易/QQ 后并入酷狗，无占位行；playlistSongs 加
  kugouSession 参数、酷狗支真拉歌（原 v83 占位 return []）。
- HomeViewModel：fetchPlaylistSongs 透传酷狗会话。
- SettingsView：标签 v134。

## 接口口径与假设边界（诚实分级）

- 已实证：安卓网关口径（1005/20489/安卓签名）收藏拉取
  gateway android ok（v133 真机）；短信登录/续期 refresh ok。
- 公开口径：每日推荐/推荐歌单/歌单拉歌/安卓取址四接口
  逐字抄 KuGouMusicApi 公开源码（module/everyday_recommend.js、
  top_playlist.js、playlist_track_all.js、song_url.js）。
- 仍是假设：四接口响应形状未真机实证。解析做宽容下钻
  （歌曲数组按 song_list/list/info/data 等键族递归找、
  条目复用 songFromPlaylistItem；歌单按
  global_collection_id/specialid + specialname 认）。
  拉空/形状不对时板块不出现、探针 count=0 定音，
  不造假数据、不占位报错。
- 界面自验：构建流程已有模拟器竖屏冷启动截图（sim-home.png
  产物），但搜索三列需输入关键词、推荐酷狗板块需真实登录态，
  模拟器验不了这两处，只能真机验；截图只验冷启动不崩。

## 真机验收

1. 盖装 v134，设置页标签 v134，酷狗昵称/会话还在。
2. 搜索任意词：网易/QQ/酷狗三列并排，每列播放本列/展开可点，
   列内封面歌名歌手不溢出。
3. 首页「推荐」浮窗：网易→QQ→酷狗三板块，酷狗每日推荐/
   推荐歌单卡片出现，查看全部、点歌播放、点歌单进歌单页。
4. 播一首酷狗收藏歌：不再报过期；设置页 kg-auth 见
   play android ok（或 H5 直接成功无此行）。
5. 任一步失败截设置页三行探针（kg-daily/kg-playlists/
   play android 的 count/code 即卡点）。

## 酷狗全路径口径审计（用户 22:14「一次把活干好」）

| 路径 | 原口径 | 改后口径 | 证据分级 |
|---|---|---|---|
| 登录（发码/短信） | 安卓 1005/20489/安卓签名 | 不变 | 已实证 login ok |
| 续期 login_by_token | 安卓 1005/20489 | 不变 | 已实证 refresh ok |
| 收藏拉取 get_all_list/get_list_all_file | H5 1014 → 鉴权失败安卓重试（v133） | 不变 | 已实证 gateway android ok |
| 收藏指纹（认领） | 同收藏拉取路 | 不变 | 已实证（同路） |
| 收藏写入 add_song/delete_songs | H5 1014 无重试 | 鉴权失败安卓口径同路重试一次，探针 write android ok/fail | 假设（与拉取同病同修，待真机） |
| 播放取址 /v5/url | H5 1014 → 移动/Web | H5 鉴权失败安卓口径（song_url.js 原样）重试一次，探针 play android ok/fail code= | 假设（22:12 报错实证 H5 被拒，安卓路待真机） |
| 下载取址 | 同 resolvePlayURL | 同播放一并覆盖 | 同上 |
| 搜索 song_search_v2 | web 1014 带 app token | 带 token 回空游客口径重试一次，探针 search guest-retry/empty code= | 已实证可用（v133 截图酷狗列有结果），兜底为假设 |
| 每日推荐 | 无（未接） | 安卓网关 everydayrec | 公开口径，响应形状假设 |
| 推荐歌单 | 无（未接） | 安卓网关 specialrec | 公开口径，响应形状假设 |
| 歌单详情 | 占位 return [] | 安卓网关 get_other_list_file_nofilt | 公开口径，响应形状假设 |
| 歌词 krcs | 无授权不带 token | 不变，加 candidates=0 探针 | 与 token 无关 |

没核到/不在本版：酷狗用户歌单列表、排行榜、FM、会员状态——
App 内无入口，未施工；官网网页登录备选路保留（收割 token
仍不可续期，仅作短信路失效兜底，设置页过期标记会明示）。

验收口径（用户定）：盖装后酷狗登录态下收藏/播放/下载/
搜索/推荐/歌词全通才算完。
