# v135 施工笔记（2026-12-14）

用户 23:15 真机实证两件：
1. v134 推荐页酷狗板块已出现（每日推荐/推荐歌单列表都有），
   点推荐歌单卡片橙字「暂时拉不到歌曲」，歌单详情拉取失败。
2. 设置页三行调试探针要求隐藏。

## 歌单详情根因（证据分级）

- 已离线验证（与上游逐字对拍）：KuGouMusicApi
  module/playlist_track_all.js 参数与 v134 一致
  （area_code/begin_idx/plat/type/mode/personal_switch/
  extend_fields/pagesize/global_collection_id、安卓签名、
  默认参数 dfid/mid/uuid="-"/appid/clientver/clienttime、
  kg 头），但上游**不带 x-router**（pubsongscdn 一行
  被注释掉）；v134 androidGatewayRequest 默认
  x-router=cloudlist.service.kugou.com，把 /pubsongs
  请求错送云歌单服务——与每日推荐/推荐歌单（各自
  显式 router 且真机已出数据）对照，错路由是首要嫌疑。
- 已离线验证（掩盖层）：v134 androidGatewayRequest
  status=0 一律抛 tokenExpired，原始码被吞、触发无
  意义续期后整链失败，UI 只见橙字无码可判。
- 仍是假设：推荐响应 id 是否为 global_collection_id
  （collection_… 形）还是 numeric specialid；响应
  歌曲数组键名形状。v135 加 idkind 形状探针 +
  extractSongs 补 file/tracks/audio_list 键族，
  真机一截定音。

## 改动

- KugouClient：
  - androidGatewayRequest：router 改可选（nil 不带
    x-router 头，与上游一致）；GET 不带
    Content-Type；status=0 按 gatewayFailure 真值表
    分流（鉴权类抛 tokenExpired 供续期，非鉴权原码
    上抛），探针 gateway android fail code= 不变。
  - playlistSongs 兜底链四程（真值表进注释）：
    ①android 上游原样（无 x-router、pagesize=30）
    ②android-cdn（x-router pubsongscdn，上游注释行）
    ③android-guest（去 token/userid 游客口径）
    ④h5（H5 公共参数+H5 签名 GET + pubsongscdn）。
    任一程 count>0 即回；全程败：有鉴权失败抛
    tokenExpired（上层续期一次整链重试），否则抛
    最后一程原错；全程空回空。每程探针
    kg-playlist-songs route=/count=/fail 码。
    查看全部页歌单点开同走 playlistSongs，一并覆盖。
  - recommendedPlaylists 探针加 idkind=
    collection|numeric|other（只记形状不记值）。
  - extractSongs 键族补 file/tracks/audio_list。
- SettingsView：三行探针默认隐藏，点顶部版本号行
  切换显隐（唤出即刷新），探针落盘照常；
  版本号行读 AppVersion.label。
- JuheMusicApp：AppVersion.label="v135" 唯一来源，
  launch 探针动态读标签（此前写死 launch v133，
  23:15 截图实证漂移）。

## v134 验收项源码层复核（无回归）

搜索三列（HomeView searchColumnsHeight 三列 HStack）、
推荐三板块（homeFeed kgDaily/kgPlaylists 两槽 +
网易→QQ→酷狗组装）、播放取址安卓重试
（play android ok/fail 探针在位）、下载同走
resolvePlayURL、收藏写安卓重试（write android
ok/fail 在位）、歌词 candidates=0 探针在位。
本版未动上述路径；androidGatewayRequest 分流改动
对收藏兜底/每日/歌单列表的影响：非鉴权失败不再
误触发续期，鉴权失败口径不变。

## 真机验收

1. 盖装 v135，设置页标签 v135，三行探针默认不见；
   点版本号行唤出、再点隐藏。
2. 推荐页点酷狗推荐歌单：进歌单页出歌、点歌能播；
   查看全部里点歌单同验。
3. 若仍拉不到：点版本号行唤出探针截 kg-auth 链，
   kg-playlist-songs route=/count=/fail 码 +
   kg-playlists idkind 即卡点。
4. 顺带回归：搜索三列、播酷狗收藏歌、下载一首、
   收藏/取消一首、歌词。
