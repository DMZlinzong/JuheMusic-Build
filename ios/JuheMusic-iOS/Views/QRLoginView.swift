import SwiftUI

/// 扫码登录弹窗：显示二维码 + 状态文案 + 取消。
/// QQ 二维码用 QQ App 摄像头扫（同一手机点下方按钮用 QQ 号密码登录）；
/// 网易二维码用网易云音乐 App 扫（同一手机点下方按钮在网易云 App 里确认）。
/// 登录成功后自动关闭。
struct QRLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @State private var showWebLogin = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("用\(loginService.source.displayName) App 扫码登录")
                    .font(.headline)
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
                        Text("二维码过期会自动换一张，不用着急；同一手机也可以点下方按钮用 QQ 号密码登录。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("同一手机点下方按钮，在网易云 App 里确认登录；也可以用另一台设备的网易云扫一扫扫这个二维码。")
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
                    if loginService.source == .qq {
                        Button("用 QQ 号密码登录") {
                            showWebLogin = true
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("在网易云 App 里确认登录") {
                            loginService.openNeteaseAppForLogin()
                        }
                        .buttonStyle(.bordered)
                    }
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
                Text("账号密码只在登录那一刻用，不存在 App 里；登录态只存本机 Keychain。")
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
            .sheet(isPresented: $showWebLogin) {
                WebLoginView(loginService: loginService)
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
