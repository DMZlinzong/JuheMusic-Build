# v154 笔记（2026-12-16）

用户真机反馈（v153）：咪咕收藏 169/169 拉满封面全；汽水搜索十四程全 empty_search（新四程也灭）；概念版「我走后·小米」取址到 CDN 连不上（chain auth/v5/mobile/web 全 no，fs.youthandroid err=-1200，vipday=1）；咪咕部分歌版权下架 440000。

## 1. 汽水搜索本机签名（sign-web 四形置首）
用户问 iPhone 本机行不行：App 内藏 WKWebView 跑官方签名脚本给搜索请求签名，同登录 sdk-glue 路线。
实现（SodaClient，+1003/−71）：sign-web-all/mixed/track/pc 四形置搜索程链首位，原十四程顺序/形状/提示/严格匹配兜底不变，胜程记忆块内置首。执行器 SodaWebSearchRunner（@MainActor 单例）：隐藏 WKWebView 挂 key window 全尺寸 alpha 0.01 常驻 warm、串行门；自备 HTML baseURL api.qishui.com 同源加载官方 sdk-glue 1.0.0.36，_SdkGlueInit bdms paths=['/luna','/passport']（登录只钩 /passport 已实证，加 /luna 是本版唯一实验变量），等 bdms.init、ttwid check/register（失败不阻断），页面上下文 fetch(credentials:'include') 让 bdms 钩子自动签名；cookie 全量注入/游客删会话 cookie/轮换合并回存；JS 12 秒 Abort、Swift 15 秒拆页、初始化 25 秒、失败缓存 60 秒；响应走与原生程相同分类/解析/胜程/empty_search 提示。冷却门真值表注释：四形有响应全被拒→内存冷却 10 分钟 skip-cooldown，胜程/登录态变化/真空/1000016/全抛错不冷却，重启可重试。探针链上限 3400→4600。
探针（只记事件/码/参数名）：search/sign-web init=ready ms zt bd ttwid keys ck；每形 http/code/len/count/outcome/rt/sign=签名参数名/ckinj；err=-7101 sdk-glue 加载失败/-7102 bdms 超时/-7106 _SdkGlueInit 缺失/-7105 无 key window/fetch-fail -7103/-7104/skip-web-dead。
验收：搜常见词看链首段。init=ready zt=1 bd=1=签名脚本跑起来；任一形 outcome=ok count>0=本机签名通并记胜程；rt=1 sign=none+empty=bdms 没给 /luna 签名；sign 有名仍 empty=bdms 签了 Luna 不认 Web 签名，本机路定音不通，下一步只能远程签名/接受现状；全灭原十四程照常、10 分钟内复搜 skip-cooldown。
仍是假设：bdms Web 签名是否被 Luna 认、paths 前缀匹配 /luna、resource timing 能抓最终 URL、常驻隐藏页 JS 不节流。编译风险点（@MainActor+WKNavigationDelegate nonisolated、callAsyncJavaScript）已按 iOS 16/Swift 5 复读，以构建为准。

## 2. 概念版 CDN 死 host 换域
实现（KugouLiteClient，+301/−16）：原候选无整曲收时种子候选同路径+同签名查询串换域预检，换域目标只放已实证 sharefs.kugou.com（其余 kugou 域是 API/路由域不凑数，swapHosts 数组可加行）；种子真值表注释（trial/不可播格式/host 已是目标不作种子）；https 实预检至多 2 条/程、去重、定性拒内存缓存 swapcached；https 不确定记 fallback+stash，定性拒同 host http 双试 3 秒，http 收才作源，http 拒/不确定（含 ATS -1022）不作源不标 host 死。超时：原预检 8→5 秒、换域 https 4 秒、http 3 秒，超时恒不确定留 fallback 不误杀；名额 6+多样化+死 host 跳过不变，换域在名额之外。CDN 全灭文案改「取到地址但连不上（CDN 节点故障），正在其他平台找可播版本」；救援链只读核对能触发（单次尝试上抛→enterFailedState→scheduleCrossPlatformRescue），未改救援。下载路径同抛错文案不完全准确，待拍板是否区分。
探针：play pre ... swap=fs.youthandroid.kugou.com scheme=https/http verdict=ok/no/maybe/swapcached；程链后缀 auth320:2ok/swapok、2no/swapno、2maybe/swapmaybe、swaphttpok。
验收：播我走后·小米，换域通 auth320:2ok/swapok 出声；不通看 swap 行 err/http（-1003 域名不对、404/403 路径签名绑 host、-1200 TLS 不通、http -1022 ATS 挡）；正常歌 mobile ok 回归、程链格式不变。
仍是假设：sharefs 全域名、签名不绑 host、http 收后播放器能播。

## 3. 咪咕版权下架文案与救援
实现（MiguClient，+294/−24）：单程拒绝分类器 refusalKind（copyright/copyright-dialog/removed/expired/vip/login/resource/refused/other，传输 network/parse，真值表注释）；全灭文案按优先级（版权下架明确说、已下架、登录失效、需要登录、会员分登录态、服务端原话、440000 无文案通用拒绝、444001 资源不可用、网络、响应异常、未返回地址），不裸码、不把 440000 猜成会员。提前判死：已试程全定性版权且 ≥2 程跨 ≥2 种程名→立即抛版权下架（登录高音质序第 3 程、其余第 2 程），混合/单程/同程名不判死。定性版权 5 分钟记忆（key 含登录有无），外层多轮重试即时同文案抛错，登录变化 key 变不误杀。探针每程加 ref=分类，全灭一行 play fail kind/tried/codes（early=1/cached=1），传输失败只记 ref 不记原始错误串。
救援核对：抛错类型不变，PlaybackService 对任何取址失败无条件 2 秒跳下一首+严格救援，版权下架照常触发；拖慢点是 AudioSourceResolver 咪咕多轮重试，靠记忆缓解（咪咕入单次尝试名单不在本版范围）。
验收：播版权歌显「咪咕版权下架」+2 秒跳+救援，探针 ref=copyright 后 play fail kind=copyright early=1 且无 LQ 444001 程；5 分钟内再播 cached=1；正常歌 pc HQ 回归；会员/断网文案不误报登录失效。
仍是假设：版权关键词集按一条实证文案外推、版权优先于登录失效、跨 2 程名判死余程确无 url。

## 离线自查
三子任务各自 git diff --check、括号平衡、调用点 grep、真值表逐行核；汽水两段 JS 过 node --check、原生程名序脚本对拍 v153。标签 v154。本机无完整 iOS SDK 未整包编译。推送需用户批准。
