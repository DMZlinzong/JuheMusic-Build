import SwiftUI

/// 登录弹窗：网易与 QQ / 汽水两套形态。
/// v7：登录只走“唤起本机 App 确认”——QQ 是把二维码存相册，再在 QQ 音乐
/// 的扫一扫里从相册选图确认；手机号+密码登录（v6）与 WKWebView 密码
/// 登录（v4–v6）已按用户要求全部删掉；不走密码。登录成功后自动关闭。
/// v11：QQ 主路是 QQ 音乐 App 扫码（安卓 createMusicAppQr），ptlogin 码
/// 降级为兜底（“换用 QQ 扫码（旧）”按钮）。
/// v28：汽水走抖音 OAuth 扫码（抖音 App 扫码确认授权）。
/// v33：网易改走官网登录页——内嵌网易官网真实登录页
/// （NeteaseWebLoginView），在官网页面里完成登录后收割 cookie 凭证；
/// 真机实证成功（盗梦者林总）。
/// v34（ITEM 1，用户定版「保留成功登陆的办法，去除其他测试流下的
/// 痕迹」）：网易在本页只剩官网登录页这一条成功路线——扫码流程 UI、
/// 中继/PC端/网页端回落按钮、服务器账号入口、路径记录与状态诊断
/// 文本全部删除；QQ / 汽水的扫码登录原样保留（好用的、不是测试痕迹）。
struct QRLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    /// v33：网易官网页登录（内嵌官网真实登录页收割凭证）。
    @State private var showNeteaseWebLogin = false
    /// v82：QQ 网页收割备用登录（扫码之外的第二条路，
    /// 内嵌 y.qq.com 收割凭证，见 QQWebLoginView）。
    @State private var showQQWebLogin = false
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
            .onChange(of: loginService.state) { _, newState in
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
            // v82：QQ 网页登录（收割成功后 LoginService 状态
            // 变 .success，本页既有的 onChange 会跟着自动关闭）。
            .sheet(isPresented: $showQQWebLogin) {
                QQWebLoginView(loginService: loginService)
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

    /// QQ / 汽水扫码登录（v33 前形态原样保留）。
    private var qrBody: some View {
        VStack(spacing: 20) {
            // v28：汽水的码是给抖音 App 扫的（抖音 OAuth），标题不能写汽水 App。
            Text(loginService.source == .qishui
                 ? "用抖音 App 扫码登录汽水音乐"
                 : "用\(loginService.source.displayName) App 扫码登录")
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
                } else if loginService.source == .qishui {
                    // v28：汽水走抖音 OAuth——扫码后要在抖音里点「确认授权」，
                    // 不是登录确认页；文案按抖音的实际交互写。
                    Text("请使用抖音 App 扫描并确认授权。同一手机点“保存二维码并打开抖音 App”，在抖音的扫一扫里选相册里的二维码确认授权；也可以用另一台设备的抖音扫一扫扫这个二维码。")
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
                } else if loginService.source == .qishui {
                    Button("保存二维码并打开抖音 App") {
                        loginService.saveQRAndOpenDouyinApp()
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
            // v28 诊断：汽水 guard 自检结论 + 过期提示——guard 是
            // 手工 DER 移植，自检失败要在扫码页直接看得见。
            if loginService.source == .qishui,
               !loginService.qishuiDiagnostic.isEmpty {
                Text(loginService.qishuiDiagnostic)
                    .font(.caption2)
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
            // v82：QQ 备用登录入口（扫码页底部次级按钮）——
            // 扫码走不通时改走 y.qq.com 网页登录收割。
            if loginService.source == .qq {
                Button("网页登录（备用）") {
                    showQQWebLogin = true
                }
                .buttonStyle(.bordered)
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

/// v72：汽水 passport 原生登录页——独立小页，不走
/// LoginService（那套是开放面 OAuth），取码/轮询全在
/// QishuiClient 的 passport 通道。体验与 QRLoginView 的
/// 扫码页一致：生成中 → 二维码 → 已扫码 → 成功自动关
/// 闭；过期/失败可重试。上游口径：码用抖音 App 扫并确
/// 认（汽水 App 扫码可能不确认）。会话 Cookie 只存本机
/// Keychain 新键，与开放面登录互不影响。
struct QishuiPassportLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .loading
    @State private var flowTask: Task<Void, Never>?

    private enum Phase {
        case loading
        case waiting(UIImage, String)
        case scanned(String)
        case backoff(String)
        case success
        case verifyNeeded(String)
        case expired(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("用抖音 App 扫码登录汽水音乐（原生）")
                    .font(.headline)
                content
                Text("原生登录的会话只存本机 Keychain，与现有汽水登录互不影响；仅用于原生面取消收藏。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .padding()
            .navigationTitle("汽水原生登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        flowTask?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .task { startFlow() }
        .onDisappear { flowTask?.cancel() }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView("正在生成二维码…")
                .padding(.vertical, 40)
        case .waiting(let image, let message):
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 220, height: 220)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text("请使用抖音 App 扫描并确认登录；汽水 App 扫码可能无法确认。也可以用另一台设备的抖音扫一扫扫这个二维码。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .scanned(let message):
            ProgressView(message)
                .padding(.vertical, 40)
        case .backoff(let message):
            ProgressView(message)
                .padding(.vertical, 40)
        case .success:
            Label("登录成功", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.green)
                .padding(.vertical, 40)
        case .verifyNeeded(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .padding(.vertical, 40)
        case .expired(let message):
            Label(message, systemImage: "qrcode")
                .font(.subheadline)
                .padding(.vertical, 40)
            Button("重新生成二维码") { startFlow() }
                .buttonStyle(.borderedProminent)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .padding(.vertical, 40)
            Button("重试") { startFlow() }
                .buttonStyle(.borderedProminent)
        }
    }

    /// 取码 → 渲染 → 轮询主循环：间隔 ≥3.5 秒；限流
    /// （backoff）退避约 55 秒后自动继续、不判死；单轮
    /// 网络抖动只在状态行留因、继续轮询。
    private func startFlow() {
        flowTask?.cancel()
        phase = .loading
        flowTask = Task {
            let client = QishuiClient.shared
            do {
                let qr = try await client.passportStartLogin()
                guard !Task.isCancelled else { return }
                // v73：data.qrcode 实为 data-URI PNG 图片本体
                // （非待编码文本，喂给 makeQRCode 必然超容）——
                // 按形态分路取图：图片直显 / 普通文本生成 /
                // qrcode 缺失时用回退链接文本生成。
                let image: UIImage
                let pngPrefix = "data:image/png;base64,"
                if qr.content.hasPrefix(pngPrefix) {
                    let base64 = String(
                        qr.content.dropFirst(pngPrefix.count))
                    guard let imageData = Data(
                            base64Encoded: base64,
                            options: [.ignoreUnknownCharacters]),
                          let decoded = UIImage(data: imageData)
                    else {
                        phase = .failed("码图解析失败，请重试")
                        return
                    }
                    image = decoded
                } else if !qr.content.isEmpty {
                    guard let generated = LoginService.makeQRCode(
                        from: qr.content) else {
                        phase = .failed("二维码生成失败，请重试")
                        return
                    }
                    image = generated
                } else if !qr.fallbackContent.isEmpty {
                    guard let generated = LoginService.makeQRCode(
                        from: qr.fallbackContent) else {
                        phase = .failed("二维码生成失败，请重试")
                        return
                    }
                    image = generated
                } else {
                    phase = .failed("二维码生成失败，请重试")
                    return
                }
                phase = .waiting(image, "等待扫码…")
                var backoffUntil: Date?
                while !Task.isCancelled {
                    if let until = backoffUntil {
                        let wait = until.timeIntervalSinceNow
                        if wait > 0 {
                            try? await Task.sleep(
                                nanoseconds: UInt64(
                                    wait * 1_000_000_000))
                        }
                        backoffUntil = nil
                        guard !Task.isCancelled else { return }
                        phase = .waiting(image, "等待扫码…")
                    } else {
                        try? await Task.sleep(
                            nanoseconds: 3_500_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    let outcome: QishuiClient.PassportPollOutcome
                    do {
                        outcome = try await client.passportPollLogin(
                            token: qr.token)
                    } catch {
                        if case .waiting = phase {
                            phase = .waiting(image, "网络抖动，重试中…")
                        }
                        continue
                    }
                    switch outcome {
                    case .success:
                        phase = .success
                        try? await Task.sleep(
                            nanoseconds: 800_000_000)
                        dismiss()
                        return
                    case .waiting(let message):
                        phase = .waiting(image, message)
                    case .scanned(let message):
                        phase = .scanned(message)
                    case .backoff(let message):
                        phase = .backoff(
                            "接口限流，自动继续（\(message)）")
                        backoffUntil = Date()
                            .addingTimeInterval(55)
                    case .verifyNeeded(let message):
                        phase = .verifyNeeded(
                            message + "（此路暂不支持短信验证）")
                        return
                    case .expired(let message):
                        phase = .expired(message)
                        return
                    case .failed(let message):
                        phase = .failed(message)
                        return
                    }
                }
            } catch {
                if !Task.isCancelled {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }
}
