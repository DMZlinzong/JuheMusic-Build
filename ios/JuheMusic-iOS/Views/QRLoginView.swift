import SwiftUI

/// v7：登录只走“唤起本机 App 确认”——QQ 是把二维码存相册，再在 QQ 音乐
/// 的扫一扫里从相册选图确认；手机号+密码登录（v6）与 WKWebView 密码
/// 登录（v4–v6）已按用户要求全部删掉；不走密码。登录成功后自动关闭。
/// v11：QQ 主路是 QQ 音乐 App 扫码（安卓 createMusicAppQr），ptlogin 码
/// 降级为兜底（“换用 QQ 扫码（旧）”按钮）。

/// v33：网易改走官网登录页——内嵌网易官网真实登录页
/// （NeteaseWebLoginView），在官网页面里完成登录后收割 cookie 凭证；
/// 真机实证成功（盗梦者林总）。
/// v34（ITEM 1，用户定版「保留成功登陆的办法，去除其他测试流下的
/// 痕迹」）：网易在本页只剩官网登录页这一条成功路线——扫码流程 UI、
/// 中继/PC端/网页端回落按钮、服务器账号入口、路径记录与状态诊断

struct QRLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    /// v33：网易官网页登录（内嵌官网真实登录页收割凭证）。
    @State private var showNeteaseWebLogin = false
    /// v86：QQ 网页收割备用登录入口已撤（用户定版：QQ 只
    /// 留扫码一条路——收割会话缺 encryptUin、天生不自足）。
    /// QQWebLoginView 与 LoginService 收割函数保留在工程
    /// 里、只是无 UI 可达，勿删。
    /// v83：酷狗官网登录页（内嵌 www.kugou.com 收割凭证，
    /// 见 KugouWebLoginView）。
    @State private var showKugouWebLogin = false

    var body: some View {
        NavigationStack {
            Group {
                if loginService.source == .netease {
                    neteaseBody
                } else if loginService.source == .kugou {
                    kugouBody
                } else {
                    qrBody
                }
            }
            .navigationTitle(loginService.source == .netease
                             ? "网易云音乐登录"
                             : (loginService.source == .kugou
                                ? "酷狗音乐登录" : "扫码登录"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        loginService.cancel()
                        dismiss()
                    }
                }
            }
            .onChange(of: loginService.state) { newState in
                if newState == .success {
                    Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        dismiss()
                    }
                }
            }
            // v33：网易官网页登录（收割成功后 LoginService 状态变
            // .success，本页既有的 onChange 会跟着自动关闭）。
            .sheet(isPresented: $showNeteaseWebLogin) {
                NeteaseWebLoginView(loginService: loginService)
            }
            // v83：酷狗官网登录页（收割落盘后 LoginService
            // 状态变 .success，本页既有的 onChange 会跟着
            // 自动关闭）。
            .sheet(isPresented: $showKugouWebLogin) {
                KugouWebLoginView(loginService: loginService)
            }
        }
    }

    /// v34：网易唯一登录形态——官网登录页入口 + 结果态。
    /// startLogin 对网易已是空转（见 LoginService），打开本页即 idle。
    private var neteaseBody: some View {
        VStack(spacing: 20) {
            Text("网易云音乐登录")
                .font(.headline)
            Text("打开网易官网登录页，在网页里完成登录，App 自动接上账号。登录态只存本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("用官网登录页登录") {
                showNeteaseWebLogin = true
            }
            .buttonStyle(.borderedProminent)
            switch loginService.state {
            case .success:
                Label("登录成功", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                    .padding(.vertical, 20)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 20)
            default:
                EmptyView()
            }
            if let detail = loginService.statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding()
    }

    /// v83：酷狗唯一登录形态——官网登录页入口 + 结果态
    /// （照 neteaseBody）。startLogin 对酷狗是待命（见
    /// LoginService），打开本页即 idle。
    private var kugouBody: some View {
        VStack(spacing: 20) {
            Text("酷狗音乐登录")
                .font(.headline)
            Text("打开酷狗官网登录页，在网页里完成登录，App 自动接上账号。登录态只存本机。收藏同步需要完整登录（拿到播放授权），半登录可以先搜索、播放免费歌曲。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("用官方登录页登录") {
                showKugouWebLogin = true
            }
            .buttonStyle(.borderedProminent)
            switch loginService.state {
            case .success:
                Label("登录成功", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                    .padding(.vertical, 20)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 20)
            default:
                EmptyView()
            }
            if let detail = loginService.statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding()
    }

    private var qrBody: some View {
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
                    // v13：显示的是哪张码就说哪张——ptlogin 码用 QQ 音乐扫会跳下载页，
                    // 必须让用户知道；QQ 音乐码才走 QQ 音乐扫一扫。
                    Text(loginService.qqShowingPtlogin
                         ? "这是 QQ 扫码（旧）：请用 QQ App 扫一扫确认；QQ 音乐扫它会跳转到下载页。QQ 音乐码获取失败时才会显示这张码。"
                         : "这是 QQ 音乐 App 的码：用 QQ 音乐扫一扫扫它；二维码过期会自动换一张，不用着急；同一手机点“保存二维码并打开 QQ 音乐 App”，在 QQ 音乐的扫一扫里选相册里的二维码确认；也可以用另一台设备的 QQ 音乐扫一扫扫这个二维码。")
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
                }
            }
            if let detail = loginService.statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // 诊断行、v19 QQ MQTT 推送摘要行均已删渲染
            //（LoginService 内部照常记录，UI 不再显示；
            // 见 V114-NOTES）。statusDetail 流程状态与
            // sameDeviceNote 操作提示属用户提示，保留。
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
    }
}
