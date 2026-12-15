# v150 三平台播放/登录修复 + 严格匹配上移

基线：本地 ios-v149（673b5f7，含汽水审计+跨平台严格兜底排队，未推送）→ ios-v150。
真机实证（v148，2026-12-16 07:50）：概念版取址 HTTP 404、auth fail/v5 empty 循环、kgl-liked ok 46、register_dev badresp；咪咕登录页无限转圈、mg skip nosession、匿名 search/play 正常；汽水无法播放、sq-liked ok 15、search/web-guest http=200 len=0 parse=fail。

## 1. 酷狗概念版取址（KugouLiteClient）
对照 MakcRe/KuGouMusicApi（MIT）原文逐项核：
- 已离线验证：上游 song_url/auth 写 notSign:true 但 request.js 只认 notSignature，实际带安卓 signature——此前抄意图漏签名，tracker 两路补签名；auth tracker 多带 x-router 是 404 头号嫌疑，首程去路由+IsFreePart、失败带路由重试；verify clientver 11561→11440；register 回包缺 raw 密文字节一路（此前 UTF8 转 String 损坏→badresp→dfid 恒 "-"→v5 empty），补 json/b64/raw 三路解析、带 token/userid、失败退避 10 分钟、真 dfid 回收。
- 兜底程：auth → auth-r → v5（320→128）→ mobile getSongInfo → web getdata；dfid="-" 用持久随机 24 位，探针标 dfid=rand/real。
- 每程探针 route/http/status/code/len/keys/url=0|1，不记凭证与完整 URL。真值表进注释。
- 假设待真机：404 死在 verify/authz 还是 auth tracker；随机 dfid 能否过验证。

## 2. 咪咕登录转圈（ThirdPartyLoginViews + MiguClient）
- 已实测（离线抓取）：原 passport URL 能渲染登录页，真机是页壳到、JS 初始化不完成且无超时/失败态→无限转。假设：apptype/logintype 等原生桥、relayState 空、无 Referer、弹窗被吞。
- 三线路自动兜底（去 apptype/logintype+relayState+Referer / sourceid=220029 / music.migu.cn 站内收割），每线路 15 秒就绪超时（JS 探针判表单，didFinish 不算就绪），全败明确错误+重试/换线路，永不无限转；WKUIDelegate 弹窗同窗打开。
- mg-login 探针：route start/timeout15s/ready inputs=/fail code=、nav host+path+参数名、cookies 名清单、shortToken 名+len；exchange 探针 http/code/pacm 来源/len/keys。短 token 失败不清无限重试的旧 bug 已修。

## 3. 汽水播放 + 搜索探针（SodaClient）
- v148 播放无逐程探针无法定音，本版补齐：play start → luna/seo（http/code/len/parse/keys/streams/enc/outcome）→ candidates → candidate fail stage → cache hit/miss → outcome 终局；download 每程 route/http/size/err。
- 已离线验证断点已修：seo 网络错掩盖 luna 原错、parsePlayback 只认顶层 track_player、url_player_info 二跳杀整程、取消被吞、sq-auth 链长 480 挤掉首程（→960）。
- 搜索三程每程一段探针（含 outcome），web-guest 空体与 web/pc-app 并读定音。
- 假设待真机：luna/seo 实际回包形状、是否全试听、解密 stage。

## 4. 搜索页严格匹配上移 + buttonStyle 修复（HomeView）
- 用户定版「严格匹配移到上方」：严格匹配可播区移到六列横滑上方，匹配/徽标/点播口径不变。
- buttonStyle 三元异型推断 bug（v148 构建失败同款）改 if/else 分支套样式。

## 离线验证
括号平衡各文件通过（字符串字面量差与基线同级）；标签 v150，无 "v149" 残留；本机无 iOS SDK 未编译。

## 真机验收（一轮）
1. 概念版播收藏歌：kgl-login register_dev ok via=、kgl-auth play route=… url=1、play ok dfid=real|rand。
2. 咪咕登录：15 秒内出表单或明确错误+重试；mg-login route ready→cookies→exchange→login ok。
3. 汽水播歌+搜索：sq-auth play 全链 outcome、search 三程段齐全。
4. 搜索页严格匹配在六列上方；回归排序/定位浮窗/推荐两列/单曲循环。
