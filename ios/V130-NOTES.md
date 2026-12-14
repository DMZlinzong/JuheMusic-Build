# V130 NOTES —— login_by_token 传输兜底链（TLS 失败修复）

基线：分支 ios-v129（v129 真机 2026-12-14 20:33
探针实证：gateway fail code=20017 auth=1 →
refresh error「TLS错误导致安全连接失败」，
kg-liked fail refresh）。分支 ios-v130，不动默认
分支。酷狗过期状态仍是测试夹具，用户未重登。

## 一、TLS 失败原因：证据分级

- 实证（真机）：续期已触发，HTTPS 连接
  login.user.kugou.com 在 iOS 上 TLS 握手失败，
  请求未到酷狗。
- 实证（本机 curl/openssl，2026-12-14，无凭证
  空 POST）：
  | 端点 | 结果 |
  |---|---|
  | https://login.user.kugou.com/v5/login_by_token | 空回包，ClientHello 后连接被掐，无 TLS |
  | http://login.user.kugou.com/v5/login_by_token | 200 JSON {"status":0,"error_code":20010} |
  | https://gateway.kugou.com/v5/login_by_token + x-router: login.user.kugou.com | 200 JSON 同上 |
  | https://gateway.kugou.com/v5/login_by_token 无 x-router | 502 |
- 公开口径：Dart kugou_api refreshToken 的
  baseURL=http://login.user.kugou.com（明文）；
  KuGouMusicApi 原版 baseURL=https://gateway
  .kugou.com + x-router 头路由到 login 服务。
- 结论：login.user.kugou.com 的 443 不提供 TLS
  服务，该服务本是明文 HTTP。我方 v126 起写死
  https 直连是唯一错误点；签名/加密与传输无关。

## 二、v130 改动

1. 传输兜底链（签名/加密/body 不变）：
   ① https://gateway.kugou.com/v5/login_by_token
      + x-router: login.user.kugou.com（TLS 正常，
      无需 ATS 例外）；
   ② http://login.user.kugou.com/v5/login_by_token
      直连（Info.plist 仅此一域 ATS 例外，
      NSIncludesSubdomains=false）。
   真值表进代码注释：传输错误→试下一程；
   status=1→成功停；status≠1 带 error_code→
   后端已答复（如 20018 拒）停、不换程；
   两程皆传输错误→回 nil 明示重新登录。
   探针逐程记：refresh ok via <程> /
   refresh <程> error <类别> / refresh fail
   code=<码>。
2. 探针链防顶掉：链长 320→480；裁剪先丢最旧
   非结果段（suppressed/gateway fail 等），
   refresh 结果段优先保留，链尾永不丢。
3. 设置页标签 v129→v130；不碰网易/QQ；
   汽水不回加；探针不记 token。

## 三、诚实边界（仍是假设）

- 本机空 POST 只证端点通、回包同形；带真
  token 的续期成功仍未实证，网页收割 token
  可能回 20018 被拒（安卓先例），届时探针见
  refresh fail code=20018 定音，只能明示重登。
- gateway 路由程的签名校验口径与直连是否
  完全一致未经真机验证；若①回签名类错误码、
  ②成功，探针逐程记录可分辨。
- 真机验收：酷狗先别重新登录，盖装 v130
  冷启动同步，截设置页 kg-auth/kg-liked 两行
  + 酷狗首数；期望见 refresh ok via gw-https
  且首数恢复，或 fail code 定音。
