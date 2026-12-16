# v152 笔记（2026-12-16）

用户真机反馈（v151）：主页一直刷新（录屏：全部喜欢 96↔2260 跳、闪「加载中」、第三方按钮蓝灰翻）；概念版与咪咕无法播放；咪咕无封面；咪咕收藏原平台 166 首只拉 50；汽水搜索仍无结果。咪咕收藏已通、概念版 legacy 路线已通（sharefs 预检 ok），勿回退。

## 1. 主页刷新循环（根因已离线核对代码）
链：咪咕每次响应轮换 pacmtoken → 写会话 → HomeView sessions onChange 全量重拉 → accountKey 含凭证指纹、令牌一轮换键就变 → 清屏 sections=[] + 加载中 → 重拉又轮换 → 循环。
修：SessionStore 身份签名（账号/provider/凭证有无，凭证值不进签名），纯令牌轮换不发布 sessions（liveSessions 恒最新、取凭证读它）；accountKey 改拼身份签名；HomeView onChange 先比签名；load 键变不清屏（有旧内容静默刷新整份替换，loading 只首载，真换人拉不到新数据退本地兜底不挂旧收藏）；第三方筛选 @AppStorage 持久化；快轮询删 30 秒无条件全量兜底与每 tick 诊断戳发布（指纹变才分槽刷新，回前台重验保留）；发布去重（签名未变不整份替换）。
真值表：同号同 provider 令牌轮换→不变不重拉；同号换 provider（酷狗网页→短信 v132）→变重拉；换号/退出/新登录→变重拉不清屏；凭证无→有→变；同号同 provider 显式重登与轮换不可区分→按轮换，下拉强制刷新。
注意：旧落盘缓存键格式变更，冷启动一次性不匹配重拉后按新键落盘。

## 2. 咪咕封面 / 取址 440000 / 分页 166
封面：parseSong 统一出口补嵌套 imgItems/albumImgs[].img、largePic 等别名，相对路径补图片域名、http 升 https；探针 cover=x/n + 命中键名。对照安卓 MiguApi + 开源 imgItems 形状（只取事实）。
取址：440000 是顶层 code 拒绝（cannot 空）。五程候选：pc 现行头 HQ→PQ → 安卓头组 PQ→HQ → 匿名 PQ → 旧 listen-url → pc LQ，逐程探针；全灭文案分 290001/会员/440000/服务端文案，不裸码。畅听领取无公开协议端点（安卓/开源均无），未臆造；官方 App 领权益后看 440000 是否消失验证。
分页：旧终止 items.count<100，服务端封顶 50/页首屏即停（166 只回 50 根因）。改 added>0 且未达 total 继续，探针逐页 items/added/songs/total；direct 直拉与 searchAll 同改。

## 3. 概念版播放 / 分页
一程收尾病全修：legacy 拆 mobile/web 独立程；auth/v5 全定性拒换路由重试；预检名额 4→6 + host 多样化 + 死 host 跳过（err=-1200 实证）；stash 剔 ogg/死 host；程间取消直抛。新序 auth320→v5-320→mobile→web→降档 128，legacy 按实证提前不删程，探针 route 值变细（auth320/v5-320/mobile/web），全灭带程链摘要。
行解析补安卓 mergeRow 口径：album_info 嵌套 album_id、mix/hash 别名全补，"0" 归一 nil，存量条目取址前搜索同 hash 回填 id。试听标记只记 fallback 不抢整曲，免费/试听口径不变。
分页同病：pagesize=300 终止 items<300，服务端回 50 即截断；改 added/total 判停，上限 100 页，逐页探针；歌单列表同改。

## 4. 汽水搜索十程
v151 App 参数组仍无结果。扩十程：mixed-pc → android-min → app-full → mixed-android → pc30 → web(Chrome134) → pc-app 平头 → beta-mixed → android-min-guest → mixed-pc-guest，胜程记忆置首。mixed 端点、安卓极简 14 参、qishui 3.0 参数组三形此前未发过；cdid/luna_register_time 持久化（此前每程新设备）；pc-app 去 x-luna 头；真空须显式码+result_groups 双齐，empty_search 换程；探针每程 http/code/len/parse/count/keys/cookie/dev/outcome，空体加 ct/cl/sc。
出处：安卓 SodaApi.searchTracksOnce + SODA-PROTOCOL §5；qishui-api（MIT）原文；music-lib（AGPL 只看协议）；mygo-music-soda 现行无搜索实现（更正 v151 注释出处）。本机匿名探针：track 各程空体（签名门形状）、mixed 回 empty_search=1（设备维度拦）；匿名机房 IP 不能定音真机带 cookie 结果。

## 离线验证 / 待真机
swiftc -parse SodaClient 通过；各文件括号平衡、残留 grep 清零；本机无完整 iOS SDK 未整包编译。
待真机：主页静置计数稳定不闪、筛选态持久；咪咕收藏 166 全量+封面 cover 命中率、取址哪程 url=1；概念版醉梦前尘程链、收藏全量；汽水搜索哪程 outcome=ok（全灭则只剩原生签名一条路，需另行拍板）。
