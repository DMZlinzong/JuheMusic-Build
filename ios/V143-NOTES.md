# v143 汽水歌单详情解析修复

用户 2026-12-15 23:47 真机探针（v142）：
me/playlist ok count=2；detail 四程全部 http=200
且 body 巨大（pc-full len=555705、pc-min 526071、
web-get 1589291、public 281625），但 code=-1、
playlist fail code=0，sq-liked fail code=0。
基于 ios-v142（6f6f8eb）新分支 ios-v143，标签
v143，默认分支不动。

## 根因（分级）

- **已实测**：数据回来了。code=-1 在本代码里只
  来自 businessCode(json==nil)，即四程响应体
  全部没解析成 JSON 对象；requireOk 随即抛
  code=0。不是请求被拒，也不是字段对不上——
  解析层整包没认出来。
- **已离线验证**：同端点开源 music-lib
  （guohuiyuan/music-lib，AGPL 只看协议事实）
  fetchPlaylistDetail 形状为顶层 playlist +
  media_resources[].entity.track_wrapper.track，
  Go json.Unmarshal 可解；现有 parseMediaResources
  本就认此形状。故死因在 JSON 解码层候选：
  字符串含非法 UTF-8（Go/Android 宽容替换，
  Swift 严格 UTF-8 解码整包 nil）、大整数正则
  误伤字符串内容、前后缀垃圾、顶层数组、
  br 压缩未解。
- **仍是假设**：具体是哪一候选，真机探针
  parse= 形状（ok/lossy/raw/extract/fail+首字节
  类+编码+utf8 有效性+错误码）一轮定音。

## 施工（全路径一次带全）

1. 响应体多策略解析 parseJSONBody：strict
   （旧口径）→ lossy（有损 UTF-8）→ raw
   （原文直解防正则误伤）→ extract（截首个
   平衡对象/数组防前后缀垃圾）；顶层数组包
   items。请求 Accept-Encoding 只给
   gzip/deflate，不给 br 机会。
2. 歌曲数组容器链深搜 parseMediaResourcesWithPath：
   候选键 media_resources/media_list/tracks/
   track_list/audios/songs/items/resources/list/
   data，深度 ≤6 逐数组试解析取最多一组并回
   路径；无候选出歌时深搜 track 对象兜底。
   extractTrack 加宽 media/track_info/song/audio/
   条目本身即 track；trackToSong 加宽 title/
   artist 字符串/album 字符串/cover/url_list。
3. 详情单页判定 detailPage 真值表：json nil
   抛 code=0 记形状；1000016 必抛过期；解析
   出歌 >0 即成功（业务码任意非过期）；出歌
   0 才走 requireOk 抛业务错/回空页换程。
   四程共用，收藏同步/歌单点开/红心复查
   同链受益。
4. 成功码逐层找：顶层/status_info/data 内层
   status_code/error_code/err_code/code；
   分页游标逐层找顶层/data/playlist 的
   has_more/next_cursor/cursor。
5. 探针：detail/<route> 记 http/code/len/
   顶层键名（只名不值，前 12）/歌曲候选路径/
   count/parse 形状；probeResp 非 ok 时带
   parse 形状。

## 离线验证

括号计数与基线同级、残留 grep、签名核对
见交付回报；本机无 iOS SDK 未编译验证。

## 真机验收（一轮）

盖装 v143 标签确认（汽水登录态保持不用重扫）；
全部喜欢含汽水首数；推荐汽水歌单点开出歌；
播汽水歌、红心取消再收藏；仍失败截 sq-auth/
sq-liked 链（detail 行 keys/path/parse 定音）。
回归三平台/单曲循环/背景/封面。
