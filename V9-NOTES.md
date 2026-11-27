# iOS v9：网易 -462 不再直接失败，继续轮询等用户完成验证

## 背景（用户实测 v8，2026-11-27）
- 网易扫码登录返 -462（“网易要求完成验证”）。Wi-Fi 下第 3 次轮询、还没扫码就出现；5G 下扫码成功到 802，但确认那一步第 2 次轮询仍报 -462。
- v8 的代码一见到 -462/8810/8821 就 `return fail(...)` 停止轮询，所以即使用户在网易云音乐里点了确认并完成验证，App 也永远收不到 803。
- 安卓证据（smali 刚核实）：NeteaseGateway.binding 对非 803 的 code 原样返回 QrStatus，不抛错、不失败；只有 803 时才 acceptLogin。-462 是“要求完成验证”的信号，不是终局错误。

## 步骤 1：LoginService.swift（neteaseLoginFlow）✅
- `case -462, 8810, 8821:` 不再 `return fail(...)`。
- 改为：首次出现时记下 R4 诊断（第几次轮询、是否到过 802，存 `riskControlNote`）；每次出现都把 statusDetail 更新为“网易要求完成验证，请在网易云音乐里点确认并完成验证（第 N 次轮询，…）”，并 `continue` 继续轮询。
- 状态保持：已扫码时 state 仍为 .scanned，未扫码时不动（仍为 .waitingForScan）。
- 轮询照旧跑满单张码 150 次预算；只有二维码过期（800）、外层 6 张码用完或用户取消才会结束。验证通过后轮询返 803，照常走 neteaseFinishLogin。
- 其余一概不动：EAPI 请求、二维码 + 相册交接、150 次轮询、6 码外层刷新、803/802/801/800 各分支均未改。没有加手机号密码登录、WKWebView、Safari 兜底。
- 函数头注释已同步更新为 v9 行为说明。

## 步骤 2：SettingsView.swift（版本号 v8 → v9）✅
- 两处 “iOS 版 v8” 均改为 “iOS 版 v9”：设置页顶部版本行（第 19 行）与简介文案里的 “聚合音乐 iOS 版 v8”（第 75 行）。
- 未动项目文件、Info.plist 与其他任何文件。

## 步骤 3：验证 ✅
- “iOS 版 v8” 全包剩余 0 处；“iOS 版 v9” 恰好 2 处（SettingsView.swift:19、75）。
- -462 分支不再含 `return fail`；neteaseLoginFlow 内剩余的 `return fail` 只有取 key / 网络 / 二维码生成失败（轮询前），与 -462 无关。
- Swift 感知括号检查（正确处理字符串插值）：LoginService.swift 与 SettingsView.swift 均 BALANCED。
- 两处改动已同步到 ~/workspace/ios-push/ 对应文件，diff 为空（SYNC_OK），可直接推送。未推送、未构建。
