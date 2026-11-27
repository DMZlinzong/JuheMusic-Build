# iOS v10：换一个全新的网易设备标识

## 背景（用户实测 v9，2026-11-27）
- 用户用另一台手机（live 摄像头，不是相册）扫 iPhone 上的二维码：扫码成功到 802，但另一台手机的网易云 App 一直卡在加载页面、不弹确认/验证；JuheMusic 侧轮询继续报 -462（第 4 次轮询、已扫码待确认）。
- 结论：问题不在扫码方式（相册/ live 摄像头都一样卡住），而是这次登录用的设备身份已被风控标记——服务端不给发确认/验证，NetEase App 那边就一直加载。v8/v9 共用的那个 deviceId（v8 首次启动生成）经历了几十次失败轮询，很可能已被标记。
- v9 的“遇 -462 继续轮询”等用户完成验证是对的，但验证界面本身不出现就永远等不到 803。必须先换一个干净的设备身份。

## 步骤 1：LoginService.swift ✅
- `NeteaseDeviceID.service` 由 `com.example.juhemusic.ios.netease.device` 改为 `…device2`：v10 首次启动即生成一个全新的 UUID 存 Keychain，取 key 与轮询共用（R3 不变）。旧条目留在原 service 名下，不再被读。
- 新增 `NeteaseDeviceID.regenerate()`（生成新 UUID 并覆盖保存）与 `LoginService.regenerateNeteaseDeviceID()`（设置页调用）：新标识若以后也被标记，用户不用等新版就能再换。
- 其余一概不动：EAPI 请求、-462 继续轮询（v9）、二维码 + 相册交接、150 次轮询、6 码外层刷新、803/802/801/800 各分支均未改。没有加手机号密码登录、WKWebView、Safari 兜底。

## 步骤 2：SettingsView.swift（版本号 v9 → v10）✅
- 两处 “iOS 版 v9” 均改为 “iOS 版 v10”：设置页顶部版本行与简介文案。
- 音乐账号区新增“更换网易设备标识”按钮（调 `loginService.regenerateNeteaseDeviceID()`），点后显示“已更换，下次扫码登录即用新标识。”附说明“网易登录反复报风控时点这个换个新身份再试”。
- 未动项目文件、Info.plist 与其他任何文件。

## 步骤 3：验证 ✅
- “iOS 版 v9” 全包剩余 0 处；“iOS 版 v10” 恰好 2 处（SettingsView.swift）。
- 新 service 名 `device2` 恰好 1 处；旧 service 名 `…device`（不含 2）剩余 0 处。
- `regenerateNeteaseDeviceID` 调用与定义各 1 处；`NeteaseDeviceID.regenerate` 定义 1 处。
- Swift 感知括号检查（正确处理字符串插值）：LoginService.swift 与 SettingsView.swift 均 BALANCED。
- 两处改动已同步到 ~/workspace/ios-push/ 对应文件，diff 为空（SYNC_OK），可直接推送。未推送、未构建。
