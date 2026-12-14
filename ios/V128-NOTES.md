# V128 NOTES —— 同步探针全覆盖 + 凭证读取口径修复

基线：分支 ios-v127（v127 真机：首页同步跑完酷狗仍 0 首，
设置页 kg-auth / kg-liked 两行仍「暂无记录」，2026-12-14
17:07 录屏实证）。分支 ios-v128，不动默认分支。

## 一、根因（调用链证据）

同步三路（手动下拉 forceManualRefresh→load→homeFeed；
前台重验 revalidateFavoritesIfStale→likedOnlyFeed；指纹
单槽 revalidateFavoritesSlots→likedOnlyFeed(onlySlot:"kg")）
酷狗槽全部汇到 MusicSourceAPI.kugouLikedSongs(session:)
（v127 时约 2890 行）。该包装层第一道守卫：

    let auth = KugouClient.auth(for: session)
    guard auth.playbackReady else {
        return ([], "我喜欢失败：收藏同步需完整登录…")
    }

守卫不过直接回 0 首、**不写任何探针**。v126 续期与
v127 全部探针写入点都在 KugouClient.likedSongs(session:)
内部（守卫之后），一次都走不到——这就是同步跑完两行
仍「暂无记录」、续期从未触发的全部原因。设置页昵称
来自 session.displayName（SettingsView 读 SessionStore），
与 playbackReady 无关，所以「账号在、收藏 0、探针空」
三者自洽。

playbackReady = userid 有效 && token 非空
（KugouClient.auth(for:)）。守卫不过即 userid 解析为空/0
或 token 解析为空：半登录落盘（LoginService 允许仅
登录级落盘）、credential 反解键名对不上、或直存
kugouToken 丢失，三支离线分不清——v128 探针带凭证
形状（有无+长度档位）真机一截图定音。

## 二、v128 改动

1. 探针全覆盖真实路径每个出口：
   - homeFeed / likedOnlyFeed 入口：kugouSession 为 nil
     写 `skip nosession`（槽位根本不建的支）；
   - 包装层守卫不过：写 `skip notready uid=.. tok=..
     cred=.. direct=.. acct=.. ready=0`（两行同写），
     文案改明示「酷狗登录已过期，请重新登录酷狗音乐
     （缺完整凭证）」，不静默装 0 首；
   - likedSongs 内部各出口（ok / ok after-refresh /
     fail notoken+形状 / fail refresh / fail
     retry-expired / fail <原始错误>）v127 已覆盖，
     fail notoken 补形状；
   - 网关失败原始码、续期事件链 v127 已覆盖。
   保证：只要同步跑过，设置页两行必有内容。
2. 凭证读取口径修复（真值表见代码注释）：
   - userid：credential 反解有效用反解值；反解空/0
     且 session.accountID 纯数字非 0 用 accountID
     （收割落盘时 accountID = userid）；都无效保持空；
   - token：键名加宽 kg_token / KugooToken 与复合内
     Token / T，并 percent-decode。
   修后 playbackReady 若转真，同步即走 likedSongs →
   网关鉴权失败（20010/20028/过期文案）→
   refreshTokenOnce → 重试一次，续不上明示重新登录
   （v126/v127 既有链，本版只是把门打开）。
3. 设置页标签 v127 → v128；不碰网易/QQ；不恢复首页
   诊断行；汽水不回加；探针只记事件/码/首数/长度
   档位，绝不记 token 值。

## 三、诚实边界（仍是假设）

- 守卫不过的子支（半登录无 token / 反解失败 / 直存
  丢失）待真机探针形状定音；若 tok=0 且 direct=0
  且 cred 里也无 token，login_by_token 无米下锅，
  只能明示重新登录——那时过期夹具使命结束。
- 续期成功路径仍未真机实证（收割 token 可能回
  20018 被拒），本版保证的是「门打开 + 全程留痕」。
- 真机验收：酷狗先别重新登录，盖装 v128 同步一次，
  截设置页两行探针 + 酷狗首数。
