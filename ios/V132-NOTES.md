# v132 笔记：短信登录探针无记录定位

## 真机实证链
- 21:20 v131 设置页：酷狗「已过期，点此登录」，kg-login 暂无记录。
- 21:21 用户报「拉取失败，已经验证码登陆一次」；截图 kg-login 仍暂无记录、kg-auth/kg-liked 停 21:20:12、过期标记仍在。
- 21:23 用户补充：退出重进短信页，输验证码后「无法点登陆」——登录按钮禁用点不动。

## 审计结论（证据分级）
已离线验证（源码实证）：
1. 探针写/读同源：kg-login 写读同 key `juhe.kugou.lastLoginProbe`、同单例；发码/登录各出口（传输错误逐程、后端码、解密失败 badresp、成功）都写探针。接线无错：红色按钮→loginSource=.kugou→sheet→kugouBody 短信页；获取验证码/登录按钮直调 KugouClient 函数。
2. 设置页探针只在 onAppear/.task 读一次；sheet 关闭不重触发 onAppear（本页从未消失），登录完回设置页三行探针与过期标记全是 @State 旧值——截图「暂无记录」不能证明没写。
3. 登录按钮禁用条件 `mobile.count != 11 || code.count < 4` 无任何提示：手机号带 +86/空格粘贴、或退出重进 @State 清空只输验证码，按钮无声灰死，登录函数从不触发，kg-login 无记录与此自洽（与 21:23 实证吻合，最可能真相）。
4. 首页账号键只含 accountID：同 userid 网页→短信换登录键不变，10 分钟 TTL 内 load 回缓存，酷狗首数停 0、kg-liked 不更新——「拉取失败」第二层。
5. 会话单槽：SessionStore 每音源一份，save 整份覆盖，provider kugouapp/kugouweb 不并存；登录成功清过期标记在 loginKugouByVerifyCode 内，同步链 sessions onChange 已有（被第 4 条挡）。

仍是假设：用户 21:21 那次到底卡在按钮禁用、还是走了官网备选页——v132 探针全出口后一次截图定音。

## v132 施工
- 探针全出口：settings tap / sms page appear mobileLen / sendcode tap→start→ok/fail / login tap→start→ok/fail / login saved provider= / web fallback tap / web login saved|fail guard|blocked downgrade / login save fail guard。只记事件与码、手机号脱敏。
- 设置页刷新：sheet onDismiss + sessions onChange 都刷新探针与过期标记。
- 按钮判读：手机号/验证码归一化（只留数字、剥 86 前缀）；禁用原因橙色小字（当前位数）；手机号 @AppStorage 跨次预填。
- 账号键含 provider+凭证 SHA-256 指纹前 8 位，同号换登录方式作废缓存重拉。
- 标签 v132。不碰网易/QQ，汽水不回加。

## 真机验收
1. 盖装 v132，点红色「已过期，点此登录」，短信页应预填手机号（或输 11 位），获取验证码，输验证码——登录按钮应可点；若灰，下方橙字写明卡在哪。
2. 登录后回设置页（不用切标签）：kg-login 应有 settings tap→sms page appear→sendcode tap/start/ok→login tap/start/ok→login saved provider=kugouapp 全链；过期标记消失。
3. 回首页等同步：酷狗首数应从 0 恢复，kg-liked 更新为 ok。
4. 任一步失败截设置页三行探针，链尾即卡点。
