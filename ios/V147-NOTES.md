# v147 笔记（2026-12-16）

用户定版：酷狗概念版 + 咪咕搜索/收藏入口，收藏并入全部喜欢 + 第三方平台分类按钮，不展示两家推荐；搜索六列 + 严格匹配可播区；试听/免费放开；汽水搜索修复；汽水每日签到/领取自动（不刷广告）。用户 01:25 明确批准继续处理本仓库。

## 施工
- MusicSource 加 kugouLite="kgl"（酷狗概念版）、migu="mg"（咪咕音乐）；Song 加 miguContentId/miguCopyrightId 可选字段。
- 新 KugouLiteClient（lite appid 3116/clientver 11440，搜索 201、取址 11430/11561；盐与 lite RSA 公钥照 MakcRe/KuGouMusicApi MIT 协议事实独立实现）：短信登录（t1/t2 lite 固定 key/iv）、login_by_token 续期（lite AES）、每日 VIP 领一天+升级畅听（日期门）、搜索 /v2/search/song、收藏 get_all_list 认领我喜欢 + get_list_all_file_v3、add_song/delete_songs（fileid）写后复查、取址 auth 路优先+v5/url 兜底（key=signKey 盐）、歌词 lyrics.kugou.com。探针 kgl-auth/kgl-liked/kgl-login。
- 新 MiguClient（公开仓只看事实）：匿名搜索 app.u.nf.migu.cn 数组响应、取址 listen PQ/HQ（cannotCode 440013/440022/440014 会员专属抛错、auditionsLength 试听照播）、歌词 lrcUrl、官方页 pacmtoken 登录（短 token 换 pacmtoken + cookie 收割兜底，轮换回存）、收藏 home-page 深搜 playlistId + my/playlist/song、add-music-list-song / h5-import-musiclist 写后复查。探针 mg-auth/mg-liked/mg-login。
- 登录页：ThirdPartyLoginViews（概念版短信表单、咪咕官方页 WebView）；QRLoginView 两分支；LoginService 待命 + thirdPartyAcceptLoginSuccess；设置页账号行自动多两行、过期重登、探针六行、退出清理。
- 收藏合并：homeFeed/likedOnlyFeed 加 kgl/mg 收藏槽（无推荐槽），assemble 两处镜像六列合并（下标 qq0/ne1/kg2/sq3/kgl4/mg5），指纹槽、accountKey kgl=/mg=、decompose/slotDisplayName/ordered/sessionMissing/count/mergingLikedDiagnostics 前缀（长前缀在前，补汽水漏项）。
- 搜索：六列横滑定宽 150；下方严格匹配区（歌名归一相等或关键词同含歌名+歌手，平台+免费/会员可播徽标，点播队列=strict 列表）。
- 第三方分类：英雄区「第三方平台」按钮切换筛选概念版+咪咕，计数行加概念版/咪咕，定位清分类。
- 试听/免费：咪咕试听照播、概念版 auth 路非会员完整 128；会员专属抛错不绕付费墙；自动跳歌口径不变。
- 汽水搜索：根因已实测为 HTTP 200 空/不可解析体（requireOk json==nil 唯一出处），Web 免签路缺上下文假设；改三程兜底 web→pc-app（pcQuery+pcGetHeaders）→web-guest，出歌>0 即回、1000016 立抛、成功空结果不换程；解析加宽 result_groups/data 内层+items/resources+深挖；探针 search/<route> http/code/len/parse/keys/count；requireOk 文案带 len/parse。
- 汽水签到：开源三仓+本地协议无签到接口记载（已核对）；照安卓 SodaCheckin 候选 9 路径探针式每日一轮，sq-auth 记每程，成功码 0/已签文案停。免费畅听本身是看广告换（不做自动刷广告），签到金币接口形状未实证。
- 冷启动：概念版续期+领 VIP、咪咕 token 校验、汽水签到，App task 内顺序跑。
- 标签 v147；三新文件入 pbxproj。

## 分级
- 已实测：汽水搜索失败形（200 空体）、汽水其余探针全 ok。
- 已离线验证：括号与基线同级、穷举 switch 全补、槽键数组全加、pbxproj 四处齐。
- 仍是假设/待真机：概念版搜索/取址/歌单响应字段名（多形状兼容+探针）、我喜欢认领判定、clientver 例外值、每日 VIP 路径；咪咕我喜欢 playlistId 字段路径、收藏响应形状、试听 url 组合；汽水签到候选路径、搜索 pc-app 程是否放行；六列横滑与严格匹配区观感。

## 验收
盖装 v147：设置页概念版短信登录+咪咕官方页登录；全部喜欢含两家首数、第三方平台按钮筛选；搜索六列横滑、严格匹配区点播；概念版/咪咕播歌、红心取消再收藏；汽水搜索出结果（探针 search/<route> 定音哪程赢）；冷启动看 kgl vip / sq checkin 探针；回归推荐四按钮两列、定位浮窗、单曲循环、背景。
