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

/// 扫码登录服务：QQ（ptlogin2）与网易（开发者中继 ncmbind）。
/// 流程全部按安卓侧 smali 核实的实现复现；会话只存 Keychain，不存账号密码。
/// 未登录 / 登录失败时不抛到上层崩溃，只把状态机置为 failed/expired，由 UI 提示。
final class LoginService: NSObject, ObservableObject {
    static let shared = LoginService()

    @Published private(set) var state: QRLoginState = .idle
    @Published private(set) var source: MusicSource = .qq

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
        Task { @MainActor in self.state = .loadingKey }
        switch source {
        case .qq:
            pollTask = Task { await self.qqLoginFlow() }
        case .netease:
            pollTask = Task { await self.neteaseLoginFlow() }
        }
    }

    // MARK: - QQ：ptlogin2 扫码

    /// ptqrshow 取二维码图 + qrsig → 轮询 ptqrlogin → 成功后跟跳转、check_sig，收 Cookie。
    /// 参数全部按 QqDirectMusicClient.smali 核实；ptqrlogin 本机实测曾被网关 403，真机待验证。
    private func qqLoginFlow() async {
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
        await MainActor.run { self.state = .waitingForScan(image: qrImage, key: qrsig) }

        // 2. 轮询 ptqrlogin。
        for _ in 0..<90 {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            let check = await qqPollOnce(token: token)
            switch check {
            case .waiting:
                continue
            case .scanned:
                await MainActor.run { self.state = .scanned }
                continue
            case .success(let redirectURL, let nickname):
                await qqFinishLogin(redirectURL: redirectURL, nickname: nickname)
                return
            case .expired:
                await MainActor.run { self.state = .expired }
                return
            case .failed(let message):
                return fail(message)
            }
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

    // MARK: - 网易：中继 ncmbind 扫码

    /// POST ncmbind/qr/key 取 key → 本地生成二维码 → 轮询 GET ncmbind/qr/check?key=。
    /// 与安卓 App（BindingRepository / AggregateAppKt NeteaseLogin）完全一致的调用形状。
    /// 注意：中继 qr/key 在本机一律返回 {"error":"未登录"}，原因未定位；真机验证。
    private func neteaseLoginFlow() async {
        let relay = URL(string: "https://cm.bileizhen.top/cm")!
        // 1. 取 key。
        var keyRequest = URLRequest(url: relay.appendingPathComponent("ncmbind/qr/key"))
        keyRequest.httpMethod = "POST"
        keyRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        keyRequest.httpBody = Data()
        let key: String
        do {
            let (data, response) = try await urlSession.data(for: keyRequest)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return fail("网易云服务不可用，请重试")
            }
            if let error = json["error"] as? String, !error.isEmpty {
                return fail("登录暂时不可用，请重试（\(error)）")
            }
            guard let value = json["key"] as? String, !value.isEmpty else {
                return fail("二维码生成失败，请重试")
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
        await MainActor.run { self.state = .waitingForScan(image: qrImage, key: key) }

        // 3. 轮询 qr/check（code：800 过期 / 801 等扫码 / 802 已扫待确认 / 803 成功）。
        for _ in 0..<90 {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            var components = URLComponents(
                url: relay.appendingPathComponent("ncmbind/qr/check"), resolvingAgainstBaseURL: false
            )!
            components.queryItems = [URLQueryItem(name: "key", value: key)]
            guard let url = components.url else { return fail("登录暂时不可用，请重试") }
            do {
                let (data, response) = try await urlSession.data(from: url)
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
                    let profile = json["profile"] as? [String: Any]
                    let uid = (profile?["uid"] as? Int).map(String.init)
                        ?? (profile?["uid"] as? String)
                    let nickname = profile?["nickname"] as? String
                    await neteaseFinishLogin(uid: uid, nickname: nickname)
                    return
                case 802:
                    await MainActor.run { self.state = .scanned }
                    continue
                case 801:
                    continue
                case 800:
                    await MainActor.run { self.state = .expired }
                    return
                default:
                    continue
                }
            } catch {
                continue
            }
        }
        await MainActor.run { self.state = .expired }
    }

    private func neteaseFinishLogin(uid: String?, nickname: String?) async {
        guard let uid, !uid.isEmpty else {
            return fail("登录成功，但没拿到账号信息，请重试")
        }
        let credential = Self.cookieHeader(from: cookieJar)
        let session = MusicSession(
            source: .netease, accountID: uid, server: nil,
            provider: "ncmbind", revision: 0,
            credential: credential.isEmpty ? nil : credential,
            expiresAt: nil, displayName: nickname
        )
        sessionStore.save(session)
        await MainActor.run { self.state = .success }
    }

    // MARK: - 工具

    private func fail(_ message: String) {
        Task { @MainActor in self.state = .failed(message) }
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
