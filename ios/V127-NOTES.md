# V127 NOTES —— 酷狗探针可见化 + 续期触发面加宽

基线：分支 ios-v126（v126 真机已装，酷狗收藏仍 0 首）。
分支 ios-v127（基于 ios-v126），不动默认分支。

## 一、为什么出 v127（v126 验收设计失误）

v126 的 kg-auth 探针借首页「酷狗 我喜欢」诊断行露出，但首页诊断行
v114 正式版清理已删渲染（HomeView.swift 注释明载），探针数据在后台
落盘、用户界面上看不到。v126 真机结果只有「酷狗仍 0 首」一个事实，
分不清是哪一支：过期码不是 20010 续期没触发 / 触发被拒（如 20018
只认 app token）/ 续上但重试仍失败 / 拉取根本没走到网关。
不恢复首页诊断行（正式版清理决定不推翻），探针改露设置页。

## 二、探针可见化

- 设置页「音乐账号」段、酷狗账号行下方加两行 caption 小字：
  1. `lastTokenRefreshProbe` 全文，为空显示「kg-auth 暂无记录」；
  2. 新增 `lastLikedFetchProbe`（粘性落盘
     juhe.kugou.lastLikedFetchProbe）：最近一次收藏拉取结局
     ok count=<首数> total=<总数> / ok after-refresh … /
     fail notoken / fail refresh / fail retry-expired /
     fail <原始错误短文>，为空显示「kg-liked 暂无记录」。
  设置页 onAppear/task 时刷新读数。只记事件与码，绝不记 token 值。
- kg-auth 探针改事件链：新事件以「 → 」追加、链长超 320 字丢最旧段，
  一张截图能看全顺序（gateway fail → refresh fail code=… 等），
  不再单事件互相顶掉。

## 三、续期触发面加宽

v126 只认网关 status=0 + error_code=20010 才触发续期，其他鉴权
失败静默报「网关返回失败」装 0 首且探针无痕。v127：

- h5GatewayRequest / h5GatewayWriteRequest：status=0 时先把原始
  code（error_code/errcode/err_code/code，顶层或 data 层首个非零）
  与文案前 40 字记进探针 `gateway fail code=<码> path=<路径>
  auth=<0/1> msg=<文案>`，再按真值表决定。
- 鉴权类真值表（代码注释同表，先表后码、已逐行核）：
  | code | 文案 | 期望 |
  |---|---|---|
  | 20010（死 token，安卓实证） | 任意 | 鉴权类，续期+重试一次 |
  | 20028（需验证/dfid 过期，公开实证） | 任意 | 鉴权类，续期+重试一次 |
  | 其他/无 | 含登录/token/过期/失效/鉴权/授权/验证 | 鉴权类，续期+重试一次 |
  | 其他/无 | 含会员/付费/vip 且无上行词 | 非鉴权，不续 |
  | 其他/无 | 其他或空 | 非鉴权，不续，原错上抛 |
  非鉴权错误绝不误报成过期；续期失败上层明示
  「酷狗登录已过期，请重新登录酷狗音乐」。
- 播放取址三路（H5/移动/Web）：鉴权码表同上（20010/20028，
  四种码名都认），PlayOutcome.expired 带原始码，触发续期前探针记
  `expired code=<码> path=play`；登录受限文案触发支补记
  `expired login-restricted path=play`（v126 此支无痕）。
- 收藏拉取/指纹/写收藏上层逻辑不变（tokenExpired → 续期一次 →
  重试一次），只是触发面由网关层加宽后四路自动受益。

## 四、版本与自查

- 设置页标签 v126 → v127；不碰网易/QQ 逻辑；汽水不回加。
- 自查：SettingsView 无 v126 标签残留；storeDownloadedFile /
  hasExpiredCode / sawExpired 残留 0；改动两文件 {} () 平衡，
  [] 与基线同差（字符串内括号，增量 +5/+5 平衡）；
  新增调用签名逐个核（gatewayFailure、authFailureCode(in:)、
  noteLikedFetchProbe、updateKugouProbes、PlayOutcome.expired(code:)
  三处 switch 与三处构造）。

## 五、诚实边界（仍是假设）

- 续期成功路径仍未经真机实证：网页收割 token 调 login_by_token
  可能回 20018 被拒（安卓实机先例），本版只是让下一次真机截图
  能定音是哪一支，不保证续得上。
- 20028 纳入鉴权类是公开资料口径（需验证/dfid 过期），续期未必
  能修 dfid 问题；探针会留下原始码供判读。
- 真机验收：酷狗仍先别重新登录，盖装 v127 后回首页同步，
  再到设置页截图酷狗行下两行探针（kg-auth 事件链 + kg-liked
  结局）即可定音；收藏恢复计数则续期实证成立。
