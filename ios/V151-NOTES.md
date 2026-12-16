# v151 三件真机修复

基线 ios-v150（6027a1f 远程/本地 c618fbd）。真机实证（2026-12-16 08:23）：概念版 play ok url=1 但播不出、救援无严格匹配（歌名带 .mp3）；咪咕登录/search ok、home-page no playlistId、mg-liked fail；汽水搜索三程全 len=0 空体，liked/reco/daily ok。

## 1. 概念版播放（KugouLiteClient/PlaybackService/AudioSourceResolver）
- 已离线验证：auth 路 need_ogg=1 是 iOS 独有（安卓 KgLiteApi 只走 /v5/url），ogg/opus AVPlayer 播不了是头号嫌疑；候选 URL 逐条预检（Range/magic/格式），ogg 定性拒后落 v5 安卓实证路线，backupUrl 换 host 兜底，http 升 https，hash_token 不拼参（安卓实证）。
- 探针记 player error domain/code 与 url host/ext，不记完整 URL/凭证。
- 歌名清洗 .mp3/.flac/.m4a 等后缀：显示与严格匹配归一都去后缀（真值表进注释），救援搜索词同步清洗。

## 2. 咪咕收藏（MiguClient）
- 已离线验证：安卓 MiguApi 明写开源无可靠咪咕收藏服务端协议、收藏走本地账本；iOS home-page 深搜是假设路径，真机无 playlistId 与此一致。
- 本版多候选键名深搜 playlistId/歌单数组 + 我的歌单列表/直拉多端点兜底，mg-liked 链式探针记 data 内层键名与候选路径（只键名）。
- 假设待真机：任一 route 出歌即服务端路线成立；全程 fail 且无候选，即证伪、转安卓本地账本口径（需上层拍板）。

## 3. 汽水搜索（SodaClient）
- 已离线验证：三程全是未签名 /luna/pc/search/track 变体，mygo-music-soda 明说公开搜索对仿设备客户端回空体、PC 搜索须原生签名，其主路是 App 端 GET /luna/search/track + 安卓参数组；iOS 此前未实现。
- 新程序：app（安卓参数组+自有 device_id/iid+安卓 UA）→ app-guest → web → pc-app → beta-app → web-guest；empty_search 判设备被拦不算真空，真空须 result_groups；探针每程 route/http/code/len/parse/count/keys/cookie/dev/outcome。
- 假设待真机：自有 device 走安卓参数组被接受（mygo 同形状有据）。

## 离线验证
git diff --check 通过；括号差与基线同级（字符串内括号）；标签 v151 无 "v150" 残留；本机无 iOS SDK 未编译。

## 真机验收
概念版播收藏（.mp3 歌名显示已清洗、能出声或探针 player error 定音）；咪咕 mg-liked 链；汽水搜索 search/app count>0 出歌；回归排序/严格匹配上移/定位浮窗。
