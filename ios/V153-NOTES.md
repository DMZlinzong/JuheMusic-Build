# v153 笔记（2026-12-16）

用户真机反馈（v152）：主页稳定 2,310；咪咕收藏 p1/p2 各 50、p3 items=0 total=169 只到 100（封面 100/100、播放 pc HQ 通）；汽水搜索十程全 empty_search/空体；概念版部分歌取址失败（别怕我伤心·小阿枫），部分通（mobile route ok）。

## 1. 咪咕分页步长（根因数字唯一吻合）
fetchPlaylistSongs 请求 pageSize=100，服务端封顶回 50 但偏移按请求值算 offset=(pageNo-1)*100：p1 回 [0,50)、p2 回 [100,150)、p3 offset 200>169 空。漏 [50,100) 与 [150,169)。v152 判停对了、步长错了。
修：pageSize=50 与封顶一致；首頁 items∈[10,50) 且未达 total 时以 items 为步长清空重拉一次（cap-restart，防封顶更小同病跳段）；direct 直拉三路由同改 50；探针加 size=。安卓咪咕收藏走本地账本无服务端分页可抄（THIRD-PROTOCOL 明示）。
验收：p1–p3 各 50、p4 items=19 songs=169 total=169，cover=169/169。证伪：size=50 后 p3 仍空则偏移假设不成立。

## 2. 汽水搜索：原生签名无独立实现路（证据定音）+ 四新程
查仓结论：music-lib/libresoda（AGPL 只看协议）搜索签名靠官方 bdms.node 或远程签名服务；qishui-api（MIT）签名头只能静态配置无生成器；Halcyon/hotdownloader（Apache-2.0）明说签名只能 bdms.node 生成、缺签名=200 空体，Halcyon 声称登录后 PC 搜索可通；其余调桌面端 bdms.node+metasecml（闭源不可再分发、iOS 无等效）；六神纯算法无许可证且 aid 不符；a_bogus 是抖音 Web 签名、Luna 实测带了不变。不伪造签名。
同包带四种未发过的协议形状置首（胜程记忆仍置首）：halcyon-web（pc search/track + 3.0 参数组只加 q/cursor/search_method + 浏览器 UA + cookie）；pc-all-luna（/luna/pc/search/all + x-luna 三头，搜索此前从未带）；all-android8478（/luna/search/all + 安卓极简 aid=8478，此前安卓程 aid 全是 PC 的 386088）；app8478（安卓全参 aid=8478）。原十程/真值表/搜索列提示/严格匹配兜底不变，探针链上限 3400。
验收：任一新程 outcome=ok count>0 即胜程；十四程全灭则定音无签名无路，下一步只能用户拍板远程签名服务（自备主机/请求发第三方）或接受现状。

## 3. 概念版部分失败
已实证缺陷：①免费 VIP 领取假成功（不管回码都标今日已领、播放路径从不确认）；②各程拒绝码/文案全丢、全灭盲报会员/版权/下架；③回填只认同 hash，hash 本身失效救不了；④privilege 从未解析。
修：领取真值表（receive/upgrade 任一 status=1 才标已领，双非 1 不标、10 分钟节流重试），播放前 await 确认（已领日零成本）；RouteRefusal 分类（20010/17/18/28→auth、文案会员→vip、版权/下架→copyright、登录→login、其余带原始码），每程探针 ref=kind:code；换 hash 救援程（零候选时严格同名同歌手搜索，rescue-mobile/web/v5-128）；全灭文案分清（未登录/CDN 连不上/登录过期/需要会员分已领未领/版权/未定性带码）；privilege 原始值只进探针攒样本；全灭探针一行程链摘要 vipday/cand/ref/chain。
仍是假设：别怕我伤心具体死因无该歌程链，v153 探针定音（救援命中出声=hash 失效实锤）。
验收：播该歌看 vip claim、play rescue hit/miss priv=、play fail ref/vipday/chain；正常歌 mobile verdict=ok 回归；搜索探针 priv 分布。

## 离线自查
git diff --check、括号增量平衡、调用点 grep、真值表注释逐行核；本机无完整 iOS SDK 未整包编译。推送需用户批准。
