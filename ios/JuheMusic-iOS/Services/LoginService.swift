import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import UIKit

/// 扫码登录的状态（供设置页的登录弹窗展示）。
enum QRLoginState: Equatable {
    case idle
    case loadingKey
    /// 二维码已就绪，等用户扫码。image 为二维码图，key 为本次登录的 key。
    case waitingForScan(image: UIImage, key: String)
    /// 已扫码，等用户在手机上点确认。
    case scanned
    case success
    case expired
    case failed(String)

    static func == (lhs: QRLoginState, rhs: QRLoginState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.loadingKey, .loadingKey), (.scanned, .scanned),
             (.success, .success), (.expired, .expired):
            return true
        case (.waitingForScan(_, let lk), .waitingForScan(_, let rk)):
            return lk == rk
        case (.failed(let lm), .failed(let rm)):
            return lm == rm
        default:
            return false
        }
    }
}

/// 扫码登录服务：QQ（ptlogin2）与网易（官方直连）。
/// 流程全部按安卓侧 smali 核实的实现复现；会话只存 Keychain，不存账号密码。
/// 未登录 / 登录失败时不抛到上层崩溃，只把状态机置为 failed/expired，由 UI 提示。
final class LoginService: NSObject, ObservableObject {
    static let shared = LoginService()

    @Published private(set) var state: QRLoginState = .idle
    @Published private(set) var source: MusicSource = .qq
    /// 同机登录提示（保存二维码后显示在扫码页）。
    @Published private(set) var sameDeviceNote: String?
    /// 当前步骤与最近一次失败原因（显示在登录页，方便反馈卡在哪一步）。
    @Published private(set) var statusDetail: String?

    private let sessionStore: SessionStore
    private var pollTask: Task<Void, Never>?
    /// 本次登录过程中收到的 Cookie（Set-Cookie 累积），登录成功时写进会话。
    private var cookieJar: [String: String] = [:]
    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(sessionStore: SessionStore = .shared) {
        self.sessionStore = sessionStore
    }

    func cancel() {
        pollTask?.cancel()
        pollTask = nil
        Task { @MainActor in self.state = .idle }
    }

    // MARK: - 入口

    func startLogin(source: MusicSource) {
        cancel()
        self.source = source
        cookieJar = [:]
        Task { @MainActor in
            self.state = .loadingKey
            self.sameDeviceNote = nil
            self.statusDetail = "正在生成二维码…"
        }
        switch source {
        case .qq:
            pollTask = Task { await self.qqLoginFlow() }
        case .netease:
            pollTask = Task { await self.neteaseLoginFlow() }
        }
    }

    /// QQ 网页账号登录页（xlogin）。s_url 为登录成功后的跳转地址，用于检测登录完成。
    /// 参数与扫码流程一致（appid 716027609、daid 383、pt_3rd_aid 100497308）。
    static let qqWebLoginURL: URL = {
        var components = URLComponents(string: "https://xui.ptlogin2.qq.com/cgi-bin/xlogin")!
        components.queryItems = [
            URLQueryItem(name: "appid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "style", value: "40"),
            URLQueryItem(name: "s_url", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            URLQueryItem(name: "low_login", value: "0"),
            URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "pt_uistyle", value: "40"),
        ]
        return components.url!
    }()

    /// 网易同机登录：在网易云 App 里打开本次登录的确认页（轮询继续跑，确认后自动进登录成功）。
    /// 优先用网易自己的 cloudmusic://open?url=（网易技术团队文档中的站内打开方式），
    /// 打不开则退到 orpheus://（只打开 App）。music.163.com/login 不在网易 Universal Link
    /// 覆盖范围（AASA 只含 /m/applink*），直接 open 只会进 Safari，所以不用 open(登录链接)。
    /// v5 修：内层登录链接改用 URLQueryItem 组装（完整 percent-encode）。v4 用 .urlQueryAllowed
    /// 拼，内层 `?codekey=` 没被编码，整条 URL 出现两个 `?`，网易的解析丢了 codekey，只开 App
    /// 不进确认页；修完后整条 URL 只有一个 `?`，任何解析方式都不会丢 codekey。
    func openNeteaseAppForLogin() {
        guard source == .netease, case .waitingForScan(_, let key) = state else { return }
        let loginURLString = "https://music.163.com/login?codekey=\(key)"
        var components = URLComponents(string: "cloudmusic://open")!
        components.queryItems = [URLQueryItem(name: "url", value: loginURLString)]
        guard let cloudURL = components.url else { return }
        if UIApplication.shared.canOpenURL(cloudURL) {
            UIApplication.shared.open(cloudURL)
            Task { @MainActor in
                self.sameDeviceNote = "正在打开网易云 App，请在里面点确认登录。"
            }
        } else if let orpheusURL = URL(string: "orpheus://"),
                  UIApplication.shared.canOpenURL(orpheusURL) {
            UIApplication.shared.open(orpheusURL)
            Task { @MainActor in
                self.sameDeviceNote = "已打开网易云 App，请在里面确认登录；若找不到确认页，可点“在 Safari 里打开登录页”，或用另一台设备的网易云扫一扫扫这个二维码。"
            }
        } else {
            Task { @MainActor in
                self.sameDeviceNote = "没找到网易云 App，请点“在 Safari 里打开登录页”，或用另一台设备的网易云扫一扫扫这个二维码。"
            }
        }
    }

    /// QQ 同机登录说明（v6）：v5 的 mqqapi://forward/url 已删——网页/内置浏览器里的确认
    /// 不更新 ptqrlogin 的二维码 token（v5 真机证实：点了确认仍未登录）。QQ 同机只留两条
    /// 可靠的：① WKWebView 密码登录（见 WebLoginView）；② 摄像头扫另一台设备的二维码。
    /// QQ SDK 一键登录见下方 QQSDKLogin（需 open.qq.com 注册 + 引 SDK，v6 未做）。

    // MARK: - QQ SDK 一键登录（预留接入点，v6 未接通）
    // 正统做法：用户在 open.qq.com 注册开发者、建应用，拿 appid → 工程引入 TencentOpenAPI SDK
    // → Info.plist 的 URL Types 加 `tencent<appid>`（如 tencent1104903684），LSApplicationQueriesSchemes
    // 加 mqq、mqqapi、tim 等 → App 入口接 openURL 回调 → 调 TencentOAuth authorize 拿 accessToken/openId。
    // v6 未做（无 appid，且 SDK 引入要改构建，本机无法验证）；v5 的 mqqapi://forward/url 已删
    // （网页确认不更新 ptqrlogin 的二维码 token，真机证实点了确认仍未登录），当前同机登录
    // 走 WKWebView 网页登录。接入时在此处实现 qqSDKLogin()，成功后把 accessToken/openId
    // 换成 p_skey/uin 会话后调用 qqSaveSession 存会话（与扫码流程同格式）。

    /// QQ 网页账号登录完成：把 WKWebView 读到的 Cookie 收进罐子，再走一次 check_sig 补齐，
    /// 然后按扫码登录同样的格式存会话。密码只在 QQ 登录页内输入，App 不读密码。
    func finishWebLogin(cookies: [String: String]) async {
        for (name, value) in cookies {
            cookieJar[name] = value
        }
        let uin = cookieJar["uin"] ?? ""
        if let checkURL = Self.qqCheckSigURL(uin: uin) {
            var checkRequest = URLRequest(url: checkURL)
            checkRequest.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
            if let (_, checkResponse) = try? await urlSession.data(for: checkRequest),
               let http = checkResponse as? HTTPURLResponse {
                captureCookies(from: http)
            }
        }
        await qqSaveSession(nickname: nil)
    }

    /// 按 cookieJar 里的 Cookie 存 QQ 会话（扫码与网页登录共用）。
    private func qqSaveSession(nickname: String?) async {
        let accountID = cookieJar["uin"] ?? ""
        guard !accountID.isEmpty else {
            return fail("登录成功，但没拿到账号信息，请重试")
        }
        let credential = Self.cookieHeader(from: cookieJar)
        let session = MusicSession(
            source: .qq, accountID: accountID, server: nil,
            provider: "qqmusic", revision: 0,
            credential: credential.isEmpty ? nil : credential,
            expiresAt: nil, displayName: nickname
        )
        sessionStore.save(session)
        await MainActor.run { self.state = .success }
    }

    // MARK: - QQ：ptlogin2 扫码

    /// ptqrshow 取二维码图 + qrsig → 轮询 ptqrlogin → 成功后跟跳转、check_sig，收 Cookie。
    /// 参数全部按 QqDirectMusicClient.smali 核实；ptqrlogin 本机实测曾被网关 403，真机待验证。
    /// v3：二维码过期后自动刷新（不再停在“已过期”让用户点重试），单次轮询失败只当网络抖动、
    /// 连续 5 次失败才报失败；同机登录见扫码页的“用 QQ 号密码登录”（网页账号登录，v4）。
    private func qqLoginFlow() async {
        // 外层：二维码过期自动刷新，最多 6 张码（约 18 分钟有效窗口）。
        for _ in 0..<6 {
            if Task.isCancelled { return }
            // 1. 取码：返回 PNG 二维码 + qrsig Cookie。
            let qrshowURL = URL(string:
                "https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=0.\(Int.random(in: 100_000...999_999))"
            )!
            let qrData: Data
            do {
                let (data, response) = try await urlSession.data(from: qrshowURL)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    return fail("二维码获取失败，请重试")
                }
                // 直接从响应头收 Cookie（不依赖 delegate 回调时序）。
                captureCookies(from: http)
                qrData = data
            } catch {
                return fail("网络异常，请重试")
            }
            guard let qrsig = cookieJar["qrsig"], !qrsig.isEmpty else {
                return fail("二维码获取失败，请重试")
            }
            let token = Self.hash33(qrsig)
            guard let qrImage = UIImage(data: qrData) else {
                return fail("二维码获取失败，请重试")
            }
            await MainActor.run {
                self.state = .waitingForScan(image: qrImage, key: qrsig)
                self.statusDetail = "等待扫码（轮询中，二维码过期会自动换一张）…"
            }

            // 2. 轮询 ptqrlogin（每 2 秒一次，单张码最多 90 次 ≈ 3 分钟）。
            var consecutiveFailures = 0
            pollLoop: for _ in 0..<90 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                let check = await qqPollOnce(token: token)
                switch check {
                case .waiting:
                    consecutiveFailures = 0
                    continue
                case .scanned:
                    consecutiveFailures = 0
                    await MainActor.run {
                        self.state = .scanned
                        self.statusDetail = "已扫码，等待在手机上点确认…"
                    }
                    continue
                case .success(let redirectURL, let nickname):
                    await MainActor.run { self.statusDetail = "已确认，正在保存会话…" }
                    await qqFinishLogin(redirectURL: redirectURL, nickname: nickname)
                    return
                case .expired:
                    // 二维码过期：跳出内层，外层自动取新码继续，不打断用户。
                    break pollLoop
                case .failed:
                    // 单次轮询失败当网络抖动，连续 5 次才报失败。
                    consecutiveFailures += 1
                    if consecutiveFailures >= 5 {
                        return fail("登录暂时不可用，请重试")
                    }
                    continue
                }
            }
            if Task.isCancelled { return }
            // 轮询结束（过期或 90 次走完）：外层自动取新码继续。
        }
        await MainActor.run { self.state = .expired }
    }

    private enum QRPollResult {
        case waiting
        case scanned
        case success(redirectURL: String, nickname: String?)
        case expired
        case failed(String)
    }

    /// 一次 ptqrlogin 轮询。响应形如 ptuiCB('66','0','','0','...','')。
    private func qqPollOnce(token: Int) async -> QRPollResult {
        var components = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin")!
        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        components.queryItems = [
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "ptqrtoken", value: String(token)),
            URLQueryItem(name: "ptredirect", value: "0"),
            URLQueryItem(name: "h", value: "1"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "g", value: "1"),
            URLQueryItem(name: "from_ui", value: "1"),
            URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "action", value: "0-0-\(timestamp)"),
            URLQueryItem(name: "js_ver", value: "20102616"),
            URLQueryItem(name: "js_type", value: "1"),
            URLQueryItem(name: "pt_uistyle", value: "40"),
            URLQueryItem(name: "aid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            URLQueryItem(name: "has_onekey", value: "1"),
        ]
        guard let url = components.url else { return .failed("登录暂时不可用，请重试") }
        var request = URLRequest(url: url)
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        if let qrsig = cookieJar["qrsig"] {
            request.setValue("qrsig=\(qrsig)", forHTTPHeaderField: "Cookie")
        }
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                return .failed("登录暂时不可用，请重试")
            }
            return Self.parsePtuiCB(text)
        } catch {
            return .failed("网络异常，请重试")
        }
    }

    /// 解析 ptuiCB('code','0','url','0','msg','nickname')。
    private static func parsePtuiCB(_ text: String) -> QRPollResult {
        guard let start = text.firstIndex(of: "("),
              let end = text.lastIndex(of: ")") else {
            return .failed("登录暂时不可用，请重试")
        }
        let inner = String(text[text.index(after: start)..<end])
        let args = inner.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
        guard let code = args.first else { return .failed("登录暂时不可用，请重试") }
        switch code {
        case "0":
            let url = args.count > 2 ? args[2] : ""
            let nickname = args.count > 5 ? args[5] : nil
            guard !url.isEmpty else { return .failed("登录暂时不可用，请重试") }
            return .success(redirectURL: url, nickname: nickname)
        case "67":
            return .scanned
        case "66":
            return .waiting
        case "65", "68":
            return .expired
        default:
            return .waiting
        }
    }

    /// 成功后跟跳转 URL 与 check_sig，收齐 Cookie 后存会话。
    private func qqFinishLogin(redirectURL: String, nickname: String?) async {
        guard let url = URL(string: redirectURL) else {
            return fail("登录暂时不可用，请重试")
        }
        // 跟跳转（URLSession 自动跟随重定向，delegate 会收沿途的 Set-Cookie）。
        var jumpRequest = URLRequest(url: url)
        jumpRequest.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        if let (_, jumpResponse) = try? await urlSession.data(for: jumpRequest),
           let http = jumpResponse as? HTTPURLResponse {
            captureCookies(from: http)
        }
        // check_sig：uin 从 Cookie 里取。
        let uin = cookieJar["uin"] ?? ""
        if let checkURL = Self.qqCheckSigURL(uin: uin) {
            var checkRequest = URLRequest(url: checkURL)
            checkRequest.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
            if let (_, checkResponse) = try? await urlSession.data(for: checkRequest),
               let http = checkResponse as? HTTPURLResponse {
                captureCookies(from: http)
            }
        }
        await qqSaveSession(nickname: nickname)
    }

    static func qqCheckSigURL(uin: String) -> URL? {
        var components = URLComponents(string: "https://ssl.ptlogin2.graph.qq.com/check_sig")
        components?.queryItems = [
            URLQueryItem(name: "uin", value: uin),
            URLQueryItem(name: "pttype", value: "1"),
            URLQueryItem(name: "service", value: "ptqrlogin"),
            URLQueryItem(name: "nodirect", value: "0"),
        ]
        return components?.url
    }

    /// hash33：h=0；逐字符 h=(h<<5)+h+c；返回 h & 0x7fffffff（smali 核实）。
    static func hash33(_ string: String) -> Int {
        var hash: Int32 = 0
        for scalar in string.unicodeScalars {
            hash = hash &* 33 &+ Int32(bitPattern: scalar.value)
        }
        return Int(hash & 0x7fffffff)
    }

    // MARK: - 网易：官方直连扫码

    /// 官方直连扫码：POST /api/login/qrcode/unikey 取 key → 本地生成二维码 → 轮询
    /// POST /api/login/qrcode/client/login（code：800 过期 / 801 等扫码 / 802 已扫待确认 / 803 成功）。
    /// v4 改动：改走新版接口 interface.music.163.com + type=3（POST 表单）。
    /// 旧 music.163.com + type=1 已被网易风控，扫码/确认后返回 -462/8821 而不是 803，
    /// v3 的轮询把这些码静默吞掉导致一直卡加载页。两接口本机实测均可用。
    /// v6：外层自动刷新（过期/90 次走完后取新 key 继续，最多 6 张码，约 18 分钟窗口），
    /// 不再 180 秒就死掉；轮询状态写进 statusDetail 显示在登录页。
    private func neteaseLoginFlow() async {
        for _ in 0..<6 {
            if Task.isCancelled { return }
            // 1. 取 key（新版官方接口）。
            let key: String
            do {
                var keyRequest = URLRequest(url: URL(string: "https://interface.music.163.com/api/login/qrcode/unikey")!)
                keyRequest.httpMethod = "POST"
                keyRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                keyRequest.httpBody = "type=3".data(using: .utf8)
                let (data, response) = try await urlSession.data(for: keyRequest)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["code"] as? Int) == 200,
                      let value = json["unikey"] as? String, !value.isEmpty else {
                    return fail("网易云服务不可用，请重试")
                }
                key = value
            } catch {
                return fail("网络异常，请重试")
            }
            // 2. 本地生成二维码（内容与安卓侧一致）。
            let qrContent = "https://music.163.com/login?codekey=\(key)"
            guard let qrImage = Self.makeQRCode(from: qrContent) else {
                return fail("二维码生成失败，请重试")
            }
            await MainActor.run {
                self.state = .waitingForScan(image: qrImage, key: key)
                self.statusDetail = "等待扫码（轮询中）…"
            }

            // 3. 轮询 client/login（新版接口 + type=3）。
            pollLoop: for _ in 0..<90 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                do {
                    var pollRequest = URLRequest(url: URL(string: "https://interface.music.163.com/api/login/qrcode/client/login")!)
                    pollRequest.httpMethod = "POST"
                    pollRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                    pollRequest.httpBody = "key=\(key)&type=3".data(using: .utf8)
                    let (data, response) = try await urlSession.data(for: pollRequest)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode) else {
                        continue
                    }
                    // 成功时响应可能带 Set-Cookie（会话凭证），先收下来。
                    captureCookies(from: http)
                    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let code = json["code"] as? Int else {
                        continue
                    }
                    switch code {
                    case 803:
                        // 803 的响应体里也可能直接带 cookie 串（MUSIC_U=…），一并收进罐子。
                        if let cookieString = json["cookie"] as? String {
                            for pair in cookieString.components(separatedBy: ";") {
                                let kv = pair.components(separatedBy: "=")
                                if kv.count >= 2 {
                                    cookieJar[kv[0].trimmingCharacters(in: .whitespaces)] =
                                        kv[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
                                }
                            }
                        }
                        let profile = json["profile"] as? [String: Any]
                        let uid = (profile?["userId"] as? Int).map(String.init)
                            ?? (profile?["uid"] as? Int).map(String.init)
                            ?? (profile?["userId"] as? String)
                            ?? (profile?["uid"] as? String)
                        let nickname = profile?["nickname"] as? String
                        await MainActor.run { self.statusDetail = "已确认，正在保存会话…" }
                        await neteaseFinishLogin(uid: uid, nickname: nickname)
                        return
                    case 802:
                        await MainActor.run {
                            self.state = .scanned
                            self.statusDetail = "已扫码，等待在手机上点确认…"
                        }
                        continue
                    case 801:
                        continue
                    case 800:
                        // 二维码过期：跳出内层，外层自动取新码继续。
                        break pollLoop
                    case -462, 8810, 8821:
                        // 风控：网易要求完成验证或换登录方式。不要再静默轮询，给用户明确提示。
                        return fail("网易要求完成验证，请换个网络重试，或改用账号登录")
                    default:
                        continue
                    }
                } catch {
                    continue
                }
            }
            if Task.isCancelled { return }
            // 轮询结束（过期或 90 次走完）：外层自动取新码继续。
        }
        await MainActor.run { self.state = .expired }
    }

    private func neteaseFinishLogin(uid: String?, nickname: String?) async {
        // client/login 的 803 可能只给 cookie 不给 profile；有 MUSIC_U 就算登录成功，
        // accountID 兜底用 "netease"。
        let accountID: String
        if let uid, !uid.isEmpty {
            accountID = uid
        } else if cookieJar["MUSIC_U"] != nil {
            accountID = "netease"
        } else {
            return fail("登录成功，但没拿到账号信息，请重试")
        }
        let credential = Self.cookieHeader(from: cookieJar)
        let session = MusicSession(
            source: .netease, accountID: accountID, server: nil,
            provider: "ncmbind", revision: 0,
            credential: credential.isEmpty ? nil : credential,
            expiresAt: nil, displayName: nickname
        )
        sessionStore.save(session)
        await MainActor.run { self.state = .success }
    }

    // MARK: - 网易：手机号+密码直登（v6，不走扫码）

    /// 手机号+密码直接登录，绕开二维码确认链路。
    /// 接口（本机实测受理明文表单）：POST https://music.163.com/api/w/login/cellphone，
    /// 表单 phone + password（MD5 十六进制）+ countrycode=86。成功返回 code 200 + profile，
    /// Set-Cookie 带 MUSIC_U；502 为账号或密码错误；-462/8810/8821 为风控。
    /// 密码只在本次请求里用一次 MD5，不存 App、不写日志。
    func neteasePhoneLogin(phone: String, password: String) async {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespaces)
        guard !trimmedPhone.isEmpty, !password.isEmpty else {
            return fail("请输入手机号和密码")
        }
        await MainActor.run { self.statusDetail = "正在登录…" }
        var request = URLRequest(url: URL(string: "https://music.163.com/api/w/login/cellphone")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = "phone=\(trimmedPhone)&password=\(MD5.hex(of: password))&countrycode=86"
        request.httpBody = body.data(using: .utf8)
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let code = json["code"] as? Int else {
                return fail("网易云服务不可用，请重试")
            }
            captureCookies(from: http)
            switch code {
            case 200:
                let profile = json["profile"] as? [String: Any]
                let uid = (profile?["userId"] as? Int).map(String.init)
                    ?? (profile?["uid"] as? Int).map(String.init)
                    ?? (profile?["userId"] as? String)
                    ?? (profile?["uid"] as? String)
                let nickname = profile?["nickname"] as? String
                await neteaseFinishLogin(uid: uid, nickname: nickname)
            case 502:
                return fail("账号或密码错误，请检查后重试")
            case -462, 8810, 8821:
                return fail("网易要求完成验证，请换个网络重试（可先关掉 VPN 再试），或改用扫码登录")
            default:
                let message = (json["message"] as? String) ?? (json["msg"] as? String)
                return fail(message?.isEmpty == false ? message! : "登录失败（\(code)），请重试")
            }
        } catch {
            return fail("网络异常，请重试")
        }
    }

    // MARK: - 工具

    private func fail(_ message: String) {
        Task { @MainActor in
            self.state = .failed(message)
            self.statusDetail = "上次失败：\(message)"
        }
    }

    /// 把 Cookie 罐拼成 Cookie 请求头。
    static func cookieHeader(from jar: [String: String]) -> String {
        jar.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
    }
    /// 本地生成二维码图（CoreImage，系统库，无需第三方）。
    static func makeQRCode(from string: String) -> UIImage? {
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale: CGFloat = 10
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// MD5（纯 Swift 实现；CryptoKit 没有 MD5）。只用于网易手机号登录时对密码做一次 MD5，
/// 不存、不记日志。标准 MD5 算法（RFC 1321）。
enum MD5 {
    static func hex(of string: String) -> String {
        digest(Array(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ input: [UInt8]) -> [UInt8] {
        // 填充：补 0x80，再补 0，直到长度 ≡ 56 (mod 64)，最后 8 字节写原始长度（bit，小端）。
        var message = input
        let bitLength = UInt64(input.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in 0..<8 { message.append(UInt8((bitLength >> (8 * i)) & 0xff)) }

        var a0: UInt32 = 0x67452301
        var b0: UInt32 = 0xefcdab89
        var c0: UInt32 = 0x98badcfe
        var d0: UInt32 = 0x10325476
        let s: [UInt32] = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
                           5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
                           4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
                           6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]
        let k: [UInt32] = [
            0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
            0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
            0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
            0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
            0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
            0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
            0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
            0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391]
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var m = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                m[i] = UInt32(message[j]) | (UInt32(message[j + 1]) << 8)
                    | (UInt32(message[j + 2]) << 16) | (UInt32(message[j + 3]) << 24)
            }
            var (a, b, c, d) = (a0, b0, c0, d0)
            for i in 0..<64 {
                var f: UInt32
                var g: Int
                switch i / 16 {
                case 0: f = (b & c) | (~b & d); g = i
                case 1: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
                case 2: f = b ^ c ^ d; g = (3 * i + 5) % 16
                default: f = c ^ (b | ~d); g = (7 * i) % 16
                }
                f = f &+ a &+ k[i] &+ m[g]
                a = d; d = c; c = b
                b = b &+ ((f << s[i]) | (f >> (32 - s[i])))
            }
            a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
        }
        var out = [UInt8]()
        for v in [a0, b0, c0, d0] {
            for i in 0..<4 { out.append(UInt8((v >> (8 * i)) & 0xff)) }
        }
        return out
    }
}

// MARK: - URLSessionDelegate：收沿途所有 Set-Cookie

extension LoginService: URLSessionDelegate, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        captureCookies(from: response)
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let http = task.response as? HTTPURLResponse {
            captureCookies(from: http)
        }
    }

    private func captureCookies(from response: HTTPURLResponse) {
        guard let url = response.url else { return }
        let fields = response.allHeaderFields
        let stringFields: [String: String] = fields.reduce(into: [:]) { result, pair in
            if let key = pair.key as? String, let value = pair.value as? String {
                result[key] = value
            }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringFields, for: url)
        for cookie in cookies {
            cookieJar[cookie.name] = cookie.value
        }
        // 兜底：直接解析 Set-Cookie 头（有的网关不走标准解析）。
        if let setCookie = fields["Set-Cookie"] as? String {
            for part in setCookie.components(separatedBy: ",") {
                let pair = part.components(separatedBy: ";").first ?? ""
                let kv = pair.components(separatedBy: "=")
                if kv.count >= 2 {
                    cookieJar[kv[0].trimmingCharacters(in: .whitespaces)] =
                        kv[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
                }
            }
        }
    }
}
