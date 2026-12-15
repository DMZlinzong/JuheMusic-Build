# v142 汽水收藏/歌单同步修复

用户 2026-12-15 23:31 真机探针（v141）：扫码登录成功
（confirmed→login ok，昵称正确），推荐 reco ok；
但 sq-auth 反复 playlist pc fail code=0 fallback
public，sq-liked fail code=1000006，全部喜欢汽水
同步不出来。基于 ios-v141（fc32dcb）新分支
ios-v142，标签 v142，默认分支不动。

## 根因（分级）

- **已实测**：登录/账号校验/推荐通，死在歌单详情
  两程：PC 私密路抛 code=0，公开路抛 1000006，
  sq-liked 的 1000006 即公开路 requireOk 抛出
  （likedSongs 链：me/playlist→我喜欢单→详情）。
- **已离线验证**：code=0 在本代码里只来自
  requireOk 的 json==nil（空/非 JSON body）或
  本地构造失败；PC 详情走 requireOk，故 code=0
  = 服务端回空响应（协议 §7 实证：缺签名/上下文
  时服务端回 HTTP 200 空 body 同形）。1000006
  协议 §2 错误码表定性为「裸调缺 App 上下文」。
  iOS v141 两程恰是最简形状：PC aid-only+旧 UA、
  beta-luna 裸 POST 无 aid/上下文头。安卓同形状
  未真机跑通收藏（安卓汽水收藏亦在攻坚），故
  不是 iOS 独有回归，是形状本身不够。
- **仍是假设**：补全上下文（pcQuery+x-luna 头）
  后 PC 详情放行——music-lib 同路径带 PC 公共
  query 组为据，未真机实证；四程兜底+逐程探针
  定音哪程通。

## 施工（全路径一次带全）

1. 歌单详情四程：pc-full（PC+pcQuery+x-luna 头
   +3.7 UA）→ pc-min（mygo 原路）→ web-get
   （cnt/web/pc_web+浏览器 UA，music-lib 公开版）
   → public（beta POST 带 aid+x-luna 头）。任一
   程出歌即回，空列表继续下一程，1000016 立即
   抛，全程失败抛末程错。收藏同步、歌单点开、
   红心复查共用此链，同病一并修。
2. 我的歌单双路：me/playlist 最简版 → 失败/空/
   无我喜欢单时 user/playlist+pcQuery（music-lib
   路2）；路1 有单无我喜欢且路2 失败回路1 保列表。
3. 收藏兜底：我喜欢详情全程失败（非过期）走
   collection/mixed track 条目同步收藏曲。
4. 探针加细：逐程 playlist <route> ok/fail
   count/code；空响应 detail/<route> http/code/
   len；me/playlist、user/playlist、collection/
   mixed count；登录 cookie 名单（只名不值）；
   红心写失败 collection/add|delete http/code/len。
5. Resp 带 bodyLen，空 body 与非 JSON 可分。

真值表见 SodaClient fetchMyPlaylistsRaw /
fetchPlaylistSongs 注释，逐行核过：空列表不算
成功、过期不兜底、路1 有单保底。

## 离线验证

SodaClient 括号差与基线同级（{ 差 1 为大整数
正则字符串内 }，基线 407/408 → 本版 445/446；
()[] 全平）；残留 grep 无旧 playlist pc fail
文案；对外签名不变（fetchMyPlaylistsRaw 私有
加参、fetchPlaylistSongsPC 私有加参）；本机无
iOS SDK 未编译验证。

## 真机验收（一轮）

盖装 v142 标签确认（汽水登录态应保持，不用重扫）；
全部喜欢含汽水首数；推荐汽水歌单点开出歌；
播汽水歌、红心取消再收藏；仍失败截 sq-auth/
sq-liked 链（逐程 route/code/len 定音）。
回归三平台/单曲循环/背景/封面。
