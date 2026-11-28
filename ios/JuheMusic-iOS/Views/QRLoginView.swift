import SwiftUI

/// 扫码登录弹窗：显示二维码 + 状态文案 + 取消。
/// v7：登录只走“唤起本机 App 确认”——网易、QQ 都是把二维码存相册，再在对应 App 的扫一扫里
/// 从相册选图确认；手机号+密码登录（v6）与 WKWebView 密码登录（v4–v6）已按用户要求全部删掉；
/// 不走密码、不走网页、不走 Safari。登录成功后自动关闭。
/// v11：QQ 主路是 QQ 音乐 App 扫码（安卓 createMusicAppQr），ptlogin 码降级为兜底
///（“换用 QQ 扫码（旧）”按钮）；网易主路用安卓同款 EAPI header。
struct QRLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("用\(loginService.source.displayName) App 扫码登录")
                    .font(.headline)
                // v23（工作流 G）：网易登录路径明示——网页端（WEAPI）为主路，
                // 失败自动回落 PC 端（EAPI）；扫码时网易云里提示的登录设备
                // 类型也随路径不同，用户据此分辨当前是哪条路。
                if loginService.source == .netease,
                   !loginService.neteasePathName.isEmpty {
                    Text("当前路径：\(loginService.neteasePathName)（网页端失败会自动切 PC 端）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                switch loginService.state {
                case .loadingKey:
                    ProgressView("正在生成二维码…")
                        .padding(.vertical, 40)
                case .waitingForScan(let image, _):
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text("打开\(loginService.source.displayName)扫一扫")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if loginService.source == .qq {
                        // v13：显示的是哪张码就说哪张——ptlogin 码用 QQ 音乐扫会跳下载页，
                        // 必须让用户知道；QQ 音乐码才走 QQ 音乐扫一扫。
                        Text(loginService.qqShowingPtlogin
                             ? "这是 QQ 扫码（旧）：请用 QQ App 扫一扫确认；QQ 音乐扫它会跳转到下载页。QQ 音乐码获取失败时才会显示这张码。"
                             : "这是 QQ 音乐 App 的码：用 QQ 音乐扫一扫扫它；二维码过期会自动换一张，不用着急；同一手机点“保存二维码并打开 QQ 音乐 App”，在 QQ 音乐的扫一扫里选相册里的二维码确认；也可以用另一台设备的 QQ 音乐扫一扫扫这个二维码。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("同一手机点“保存二维码并打开网易云 App”，在网易云 App 的扫一扫里选相册里的二维码确认；也可以用另一台设备的网易云扫一扫扫这个二维码。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                case .scanned:
                    ProgressView("已扫码，请在手机上点确认")
                        .padding(.vertical, 40)
                case .success:
                    Label("登录成功", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                        .padding(.vertical, 40)
                case .expired:
                    Label("二维码已过期，请重新生成", systemImage: "qrcode")
                        .font(.subheadline)
                        .padding(.vertical, 40)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 40)
                case .idle:
                    EmptyView()
                }
                if case .waitingForScan = loginService.state {
                    // v13：只有 QQ 音乐码才提供“保存并打开 QQ 音乐 App”——ptlogin 码存相册
                    // 再用 QQ 音乐扫会跳下载页，按钮只会误导。
                    if loginService.source == .qq, !loginService.qqShowingPtlogin {
                        Button("保存二维码并打开 QQ 音乐 App") {
                            loginService.saveQRAndOpenQQMusicApp()
                        }
                        .buttonStyle(.borderedProminent)
                    } else if loginService.source != .qq {
                        Button("保存二维码并打开网易云 App") {
                            loginService.saveQRAndOpenNeteaseApp()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                if let detail = loginService.statusDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                // v19 诊断：QQ 音乐扫码的 MQTT 推送摘要（订阅/每条推送一行），
                // 方便用户截图反馈服务端到底发了什么。
                if !loginService.qqDebugLog.isEmpty {
                    Text(loginService.qqDebugLog)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if let note = loginService.sameDeviceNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if case .expired = loginService.state {
                    Button("重新生成二维码") {
                        loginService.startLogin(source: loginService.source)
                    }
                    .buttonStyle(.borderedProminent)
                } else if case .failed = loginService.state {
                    Button("重试") {
                        loginService.startLogin(source: loginService.source)
                    }
                    .buttonStyle(.borderedProminent)
                }
                // v13：已在显示 ptlogin 码时不再显示“换用 QQ 扫码（旧）”（就是同一张码）。
                if loginService.source == .qq, !loginService.qqShowingPtlogin {
                    switch loginService.state {
                    case .waitingForScan, .failed, .expired:
                        Button("换用 QQ 扫码（旧）") {
                            loginService.startQQPtloginLogin()
                        }
                        .buttonStyle(.bordered)
                    default:
                        EmptyView()
                    }
                }
                if loginService.source == .qq {
                    Text("若 QQ 音乐的扫一扫也扫不了相册里的二维码，同机登录需等 QQ SDK 接入（在 connect.qq.com 注册应用拿 appid 后开通）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Text("同机登录只走本机 App 确认：二维码先存相册，再在对应 App 的扫一扫里从相册选图确认；登录态只存本机 Keychain。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .padding()
            .navigationTitle("扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        loginService.cancel()
                        dismiss()
                    }
                }
            }
            .onChange(of: loginService.state) { _, newState in
                if newState == .success {
                    Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        dismiss()
                    }
                }
            }
        }
    }
}
