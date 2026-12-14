# v133 紧急修复：v132 真机闪退无法打开

实证：用户 2026-12-14 21:34 报 v132 盖装后闪退无法打开；v131 能打开（设置页截图）。

## 崩溃点审计（证据分级）
已离线验证：v132 diff（6 文件）逐行审完，启动路径新增仅两处——
RecommendationsService.accountKey SHA-256 指纹（SHA256.hex 有 guard、
prefix(8) 安全、init 调用同 v131 位置）与 SettingsView
.onChange(of: sessions)（三页常驻 ZStack，启动即注册；回调只写
@State 探针，不改 sessions，无递归环）。QRLoginView @AppStorage 与
noteLoginTap 均不在冷启动路径（短信页未打开不执行）。diff 内无强制
解包、数组越界、类型转换崩。
仍是假设：确切崩溃点未定位（无崩溃日志）；不排除盖装/签名层因素。

## 修法（回退可疑改动保启动，功能保留）
- SettingsView：移除 .onChange(of: sessions)，探针刷新靠
  onDismiss + onAppear（登录落盘在 sheet 内，关闭即刷新）。
- QRLoginView：@AppStorage 回退 @State + 手动 UserDefaults
  预填/保存，跨次预填保留。
- JuheMusicApp .task 首行 noteLoginTap("launch v133") 启动留痕。
- accountKey 指纹保留（审计安全且为 v132 必要修复）。
- 标签 v133。

## 验收
盖装 v133 冷启动能打开、设置页标签 v133、kg-login 见 launch v133；
再走短信登录全链。若仍闪退，需崩溃日志（设置-隐私-分析数据）或
先卸载重装排除盖装层，并回报。

## 扩围（21:35 实证）
- 短信登录+续期已真机实证：login ok 21:20:33、refresh ok via
  gw-https 三次；21:35 重登 login/refresh ok 会话在。
- 会话丢失：全仓清会话只有设置页「退出」一处、无确认紧挨
  「重新登录」；用户 21:23「再次退出后」手动退出为最可能真相
  （盖装/回退不清 Keychain 会话）。修：退出二次确认 +
  session cleared logout-confirm 探针。
- register_dev badresp：探针带形状 len/head，明文 JSON 兜底直读。
- 昵称：username=kgopen 账号名，字段优先级改 nickname 先，
  login fields 键名探针定音。
- kg-liked fail refresh：app token 走 H5 网关 20017 嫌疑，
  鉴权失败先安卓口径（1005）同路重试；30s 抑制窗内上次续期
  成功则回当前 auth 重试拉取，不再误判 fail。
- accountKey 指纹保留（同号换登录方式作废缓存）。
验收：盖装能打开→短信登录→refresh ok→酷狗首数恢复→冷启动会话还在。
