import CommonCrypto
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Photos
import Security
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

/// 网易 EAPI 加密（v8）：按安卓 smali（NeteaseCrypto.eapi / NeteaseTransport）原样复现。
/// digest = MD5("nobody" + path + "use" + json + "md5forencrypt") 小写 hex；
/// data = path + "-36cd479b6b5-" + json + "-36cd479b6b5-" + digest；
/// params = AES-128-ECB/PKCS5Padding（key "e82ckenh8dichen8"）加密后转大写 hex。
/// CryptoKit 没有 MD5 与 AES-ECB，这里用 CommonCrypto，无第三方库。
/// 明文 JSON = 业务参数 + "e_r": false + "header": {桌面指纹}；业务参数同时放顶层与 header 内。
enum NeteaseEAPI {
    static let key = "e82ckenh8dichen8"
    static let separator = "-36cd479b6b5-"
    static let desktopUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0.0.0 Safari/537.36"
    static let desktopAppVersion = "3.1.17.204416"
    static let desktopOSVersion = "Microsoft-Windows-10-Professional-build-19045-64bit"

    /// 组装明文 JSON 并算出 params。path 用完整 api path（如 "/api/login/qrcode/unikey"）。
    /// v23（工作流 F 对齐）：新增 cookies 参数——安卓 NeteaseTransport 会把
    /// 会话 Cookie 整体并入 header JSON（profile 字段 + deviceId/channel/
    /// __remember_me 之后、__csrf 之前），且 __csrf 取 Cookie 里的同名值
    /// （没有则 ""）。v22 及之前 iOS 的 header 从不带 Cookie，是与安卓
    /// 线上构造唯一找出的字段级差异，现补齐。
    static func params(
        path: String, payload: [String: Any], headerBusiness: [String: String],
        deviceId: String, requestId: String,
        cookies: [String: String] = [:]
    ) -> String? {
        var header: [String: Any] = [
            "os": "pc",
            "appver": desktopAppVersion,
            "osver": desktopOSVersion,
            "deviceId": deviceId,
            "channel": "netease",
            "__remember_me": "true",
        ]
        for (key, value) in headerBusiness { header[key] = value }
        for (key, value) in cookies { header[key] = value }
        header["__csrf"] = cookies["__csrf"] ?? ""
        header["requestId"] = requestId
        var body: [String: Any] = payload
        body["e_r"] = false
        body["header"] = header
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body, options: []),
              let json = String(data: jsonData, encoding: .utf8) else { return nil }
        let digest = md5Hex("nobody" + path + "use" + json + "md5forencrypt")
        let plain = path + separator + json + separator + digest
        guard let plainData = plain.data(using: .utf8) else { return nil }
        return aesECBEncryptUpperHex(plainData)
    }

    static func md5Hex(_ string: String) -> String {
        guard let data = string.data(using: .utf8) else { return "" }
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// AES-128-ECB + PKCS7 填充，输出大写 hex（与安卓 `hex(...).toUpperCase()` 一致）。
    static func aesECBEncryptUpperHex(_ data: Data) -> String? {
        guard let keyData = key.data(using: .utf8), keyData.count == kCCKeySizeAES128 else { return nil }
        let cryptLength = data.count + kCCBlockSizeAES128
        var cryptData = Data(count: cryptLength)
        var numBytesEncrypted: size_t = 0
        let status = keyData.withUnsafeBytes { keyPtr in
            data.withUnsafeBytes { dataPtr in
                cryptData.withUnsafeMutableBytes { cryptPtr in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128),
                            CCOptions(kCCOptionECBMode) | CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, kCCKeySizeAES128,
                            nil,
                            dataPtr.baseAddress, data.count,
                            cryptPtr.baseAddress, cryptLength,
                            &numBytesEncrypted)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        cryptData.count = numBytesEncrypted
        return cryptData.map { String(format: "%02X", $0) }.joined()
    }
}

/// 网易 WEAPI 加密（v23 工作流 G）：网页端构造，直连 music.163.com/weapi/。
/// 按公开标准 + 安卓 NeteaseCrypto.weapi 同常量复现：
/// - 明文 JSON = 业务参数 + "e_r": false + "csrf_token"（安卓 transport 的
///   WEB 编码正是这个形状，不带 EAPI 的 header 对象）；
/// - params = AES-128-CBC 两次：先用预设 key "0CoJUm6Qyw8W8jud" 加密后
///   base64，再用随机 16 位 secret key 加密再 base64；IV 固定
///   "0102030405060708"，PKCS7 填充；
/// - encSecKey = secret 反转后做无填充 RSA（公钥即下方 base64 DER，
///   与安卓 NeteaseCrypto 里的公钥串逐字一致），结果 128 字节转小写 hex。
/// RSA 走 Security 框架的 .rsaEncryptionRaw（无填充，与 weapi 的裸 RSA
/// 一致）；若系统拒绝（返回 nil），网页端整体失败、按设计回落 PC/EAPI 路。
enum NeteaseWEAPI {
    static let presetKey = "0CoJUm6Qyw8W8jud"
    static let iv = "0102030405060708"
    static let rsaPublicKeyBase64 =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB"
    static let secretAlphabet =
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

    static func params(
        payload: [String: Any], csrf: String
    ) -> (params: String, encSecKey: String)? {
        var body: [String: Any] = payload
        body["e_r"] = false
        body["csrf_token"] = csrf
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body, options: []),
              let json = String(data: jsonData, encoding: .utf8) else { return nil }
        let secret = String((0..<16).map { _ in secretAlphabet.randomElement() ?? "a" })
        guard let first = aesCBCBase64(json, key: presetKey),
              let second = aesCBCBase64(first, key: secret),
              let encSecKey = rsaRawEncryptHex(String(secret.reversed())) else {
            return nil
        }
        return (second, encSecKey)
    }

    /// AES-128-CBC + PKCS7，输出 base64（WEAPI 两段加密共用）。
    static func aesCBCBase64(_ text: String, key: String) -> String? {
        guard let keyData = key.data(using: .utf8), keyData.count == kCCKeySizeAES128,
              let ivData = iv.data(using: .utf8),
              let plainData = text.data(using: .utf8) else { return nil }
        let cryptLength = plainData.count + kCCBlockSizeAES128
        var cryptData = Data(count: cryptLength)
        var numBytesEncrypted: size_t = 0
        let status = keyData.withUnsafeBytes { keyPtr in
            ivData.withUnsafeBytes { ivPtr in
                plainData.withUnsafeBytes { dataPtr in
                    cryptData.withUnsafeMutableBytes { cryptPtr in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, kCCKeySizeAES128,
                                ivPtr.baseAddress,
                                dataPtr.baseAddress, plainData.count,
                                cryptPtr.baseAddress, cryptLength,
                                &numBytesEncrypted)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        cryptData.count = numBytesEncrypted
        return cryptData.base64EncodedString()
    }

    /// 无填充 RSA 加密（weapi encSecKey）：输入为反转后的 secret（16 字节），
    /// 输出 128 字节密文的小写 hex（256 字符）。
    static func rsaRawEncryptHex(_ text: String) -> String? {
        guard let der = Data(base64Encoded: rsaPublicKeyBase64),
              let plain = text.data(using: .utf8) else { return nil }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let publicKey = SecKeyCreateWithData(
            der as CFData, attributes as CFDictionary, nil
        ) else { return nil }
        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            publicKey, .rsaEncryptionRaw, plain as CFData, &error
        ) as Data? else { return nil }
        return encrypted.map { String(format: "%02x", $0) }.joined()
    }
}

/// 网易 EAPI deviceId：首次生成 UUID（小写）存 Keychain，之后一直用同一个（R3，
/// 取 key 与轮询必须同一 deviceId；不随启动重生）。
/// v10：service 名加了代际后缀（device → device2），v10 首次启动即生成一个全新的
/// deviceId——v8/v9 那个用了很多次、反复报 -462，很可能已被风控标记。旧 Keychain
/// 条目留在原 service 名下，不再被读。
/// v23：去掉 private——工作流 B 的网易匿名取址（MusicSourceAPI）要共用
/// 同一个 deviceId（与登录共用一个设备身份，和安卓 gateway 共用 session
/// deviceId 同理）。
enum NeteaseDeviceID {
    private static let service = "com.example.juhemusic.ios.netease.device2"
    private static let account = "deviceId"

    static func current() -> String {
        if let saved = read(), !saved.isEmpty { return saved }
        let fresh = UUID().uuidString.lowercased()
        save(fresh)
        return fresh
    }

    /// v10：手动换一个全新的 deviceId（设置页“更换网易设备标识”调用）。
    /// 旧标识若也被风控标记，用户不用等新版就能再换。
    static func regenerate() -> String {
        let fresh = UUID().uuidString.lowercased()
        save(fresh)
        return fresh
    }

    private static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    private static func save(_ value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}

/// 网易专用持久 Cookie 罐（v29，V29-AUDIT §3.1 关 G1）：与 deviceId
/// 同生命周期、同存 Keychain（JSON 字典）。安卓 NeteaseCredential.cookies
/// 是全 App 生命周期持久罐——平时浏览/搜索/游客取址的回包都在攒罐，
/// 登录开始不清空；iOS 此前 cookieJar 在每次 startLogin 被倒空、且
/// MusicSourceAPI 的游客 EAPI 调用根本不收 Set-Cookie，开扫码页时罐子
/// 必然是冷的，这是直连构造与安卓唯一未关的字段级差距。
/// 本罐规矩：LoginService 与 MusicSourceAPI 的**全部**网易请求（登录
/// 轮询、游客 EAPI、带会话 EAPI、WEAPI）共用一份；每发响应都把
/// Set-Cookie 并入并落盘；startLogin 永不清空。QQ 的罐子（LoginService
/// 的 cookieJar）与本罐分开，互不清、互不写。
/// 内存里留一份缓存（NSLock 串行化，登录流程/URLSession 回调/
/// MusicSourceAPI 后台任务都会碰），Keychain 只在 merge 时写。
enum NeteaseCookieJar {
    private static let service = "com.example.juhemusic.ios.netease.cookiejar"
    private static let account = "cookies"
    private static let lock = NSLock()
    private static var cache: [String: String]?

    /// 当前罐内容快照（独立副本）。
    static func all() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    /// 罐内 cookie 名（排序后）——只供诊断记名取证，绝不记值。
    static func names() -> [String] {
        all().keys.sorted()
    }

    /// 并入一批 cookie 并落盘（空批直接返回，不写 Keychain）。
    static func merge(_ newCookies: [String: String]) {
        guard !newCookies.isEmpty else { return }
        lock.lock()
        var jar = loadLocked()
        for (name, value) in newCookies { jar[name] = value }
        cache = jar
        lock.unlock()
        save(jar)
    }

    /// 从一发 HTTP 响应里解析 Set-Cookie 并入罐（标准 HTTPCookie 解析
    /// + Set-Cookie 头兜底拆分，与 LoginService.captureCookies 旧解析
    /// 同款）。LoginService（登录路）与 MusicSourceAPI（读路/取址）
    /// 的全部网易响应都经这里入罐。
    static func capture(from response: HTTPURLResponse) {
        merge(parseSetCookies(from: response))
    }

    /// 解析一发响应的 Set-Cookie 为名值字典（不入罐，供 captureCookies
    /// 按域名分流时复用同一套解析）。
    static func parseSetCookies(from response: HTTPURLResponse) -> [String: String] {
        guard let url = response.url else { return [:] }
        var parsed: [String: String] = [:]
        let fields = response.allHeaderFields
        let stringFields: [String: String] = fields.reduce(into: [:]) { result, pair in
            if let key = pair.key as? String, let value = pair.value as? String {
                result[key] = value
            }
        }
        for cookie in HTTPCookie.cookies(
            withResponseHeaderFields: stringFields, for: url
        ) {
            parsed[cookie.name] = cookie.value
        }
        // 兜底：直接解析 Set-Cookie 头（有的网关不走标准解析）。
        if let setCookie = fields["Set-Cookie"] as? String {
            for part in setCookie.components(separatedBy: ",") {
                let pair = part.components(separatedBy: ";").first ?? ""
                let kv = pair.components(separatedBy: "=")
                if kv.count >= 2 {
                    parsed[kv[0].trimmingCharacters(in: .whitespaces)] =
                        kv[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return parsed
    }

    /// 调用前须持有 lock。
    private static func loadLocked() -> [String: String] {
        if let cache { return cache }
        let loaded = read()
        cache = loaded
        return loaded
    }

    private static func read() -> [String: String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let jar = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return jar
    }

    private static func save(_ jar: [String: String]) {
        guard let data = try? JSONEncoder().encode(jar) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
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
    /// QQ 当前显示的是不是 ptlogin 码（旧）：QQ 音乐码获取失败兜底后为 true，
    /// 扫码页据此换文案（ptlogin 码用 QQ 音乐扫会跳下载页，必须让用户知道这是哪张码）。
    @Published private(set) var qqShowingPtlogin = false
    /// v19 诊断：QQ 音乐扫码的 MQTT 推送摘要（每条一行，最多留最后 6 行），
    /// 扫码页小字显示——定位“点确认后没反应”到底是没收到推送还是推送被误分。
    @Published private(set) var qqDebugLog: String = ""
    // v34（ITEM 1）：网易路径名 / 路径记录 / 服务器账号前置门 /
    // 回落按钮四个 @Published 与路径记录原始条目随扫码·中继死代码
    // 一并删除（网易只剩官网登录页路线，无路可记、无路可回落）。

    private let sessionStore: SessionStore
    private var pollTask: Task<Void, Never>?
    /// 本次登录过程中收到的 Cookie（Set-Cookie 累积），登录成功时写进会话。
    /// v29：本罐自此只是 **QQ 的罐子**（ptlogin 的 qrsig、QQ 音乐码的
    /// uin/key）；网易改走 NeteaseCookieJar 持久罐（见文件上方定义），
    /// 两罐分开、互不清、互不写——此前共用一罐且 startLogin 无条件
    /// 倒空，正是审计 G1 的冷罐成因。
    /// v13：必须加锁——cookieJar 被三条线程同时碰：主线程（startLogin/cancel 的
    /// `cookieJar = [:]`）、登录流程任务（协作池线程：qqPollOnce 读 qrsig、qqMusicQRLogin
    /// 写 uin/key、803 回调写 cookie）、URLSession delegate 回调（captureCookies，
    /// delegate 队列线程）。Dictionary 并发读写即内存破坏（EXC_BAD_ACCESS），重试/重开
    /// 扫码界面时偶发闪退的根因（v12 审计漏了它）。get/set 各自加锁，返回/存入的都是
    /// 独立副本，底层存储永不同时被两线程改；下标写是 get+set 两次加锁，极端并发下
    /// 可能丢一个 Cookie（只影响登录成败、不崩溃，失败后流程会重取）。
    private let cookieLock = NSLock()
    private var _cookieJar: [String: String] = [:]
    private var cookieJar: [String: String] {
        get { cookieLock.lock(); defer { cookieLock.unlock() }; return _cookieJar }
        set { cookieLock.lock(); defer { cookieLock.unlock() }; _cookieJar = newValue }
    }
    /// v29：网易持久罐快照（读一律经它，写一律经 NeteaseCookieJar.merge）。
    private var neteaseJar: [String: String] { NeteaseCookieJar.all() }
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
        Task { @MainActor in
            self.state = .idle
            self.qqShowingPtlogin = false
        }
    }

    // v34（ITEM 1）：regenerateNeteaseDeviceID 已删——它只被设置页
    // 「更换网易设备标识」按钮调用（测试期痕迹，按钮已删）；
    // NeteaseDeviceID 本体保留（EAPI 构造仍在用）。

    // MARK: - 入口

    /// v13：新任务先等旧任务完全停下再跑流程。`cancel()` 只发取消信号不等停下，
    /// 旧任务若还在轮询/等 MQTT，新旧两轮会同时跑（都改 state、都碰 cookieJar）。
    /// 旧任务的 await 全部可取消（URLSession data / Task.sleep / socket.receive
    /// 都会响应取消，Task.isCancelled 检查点齐全），等它停下不会挂住。
    func startLogin(source: MusicSource) {
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        self.source = source
        // v29（审计 §3.1）：只有 QQ 登录才倒空 QQ 罐；网易持久罐
        // 永不在此清空（安卓登录开始不清空罐，正是 G1 的修法）；

        if source == .qq { cookieJar = [:] }
        Task { @MainActor in
            self.state = .loadingKey
            self.sameDeviceNote = nil
            self.statusDetail = "正在生成二维码…"
            self.qqShowingPtlogin = false
        }
        switch source {
        case .qq:
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await self.qqLoginFlow()
            }
        case .netease:
            // v34（ITEM 1）：网易扫码/中继流程已删，只剩官网登录页
            // 一条路线（neteaseAcceptWebLoginCookies）——打开登录页
            // 即待命：不生成二维码、不跑流程，状态落 idle。
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await MainActor.run {
                    self.state = .idle
                    self.statusDetail = nil
                }
            }
        case .kugou:
            // v83（一期）：酷狗只有官网登录页收割一条路线
            // （kugouAcceptWebLoginCookies）——与网易同款待命：
            // 不生成二维码、不跑流程，状态落 idle。
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await MainActor.run {
                    self.state = .idle
                    self.statusDetail = nil
                }
            }
        case .qishui:
            // v140：汽水扫码走 SodaLoginView（隐藏
            // WKWebView 官方 SDK 页）——本服务只待命，
            // 收割落盘后 sodaAcceptLoginSuccess 置成功态。
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await MainActor.run {
                    self.state = .idle
                    self.statusDetail = nil
                }
            }
        case .kugouLite, .migu:
            // v147：概念版短信表单 / 咪咕官方页自走流程，
            // 本服务只待命，落盘后 thirdPartyAccept 置成功。
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await MainActor.run {
                    self.state = .idle
                    self.statusDetail = nil
                }
            }
        }
    }

    /// v147：第三方登录成功收口（会话已由 client 落盘）。
    func thirdPartyAcceptLoginSuccess(source: MusicSource) {
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        self.source = source
        Task { @MainActor in
            self.state = .success
            self.statusDetail = nil
        }
    }

    /// 扫码页“换用 QQ 扫码（旧）”按钮：只走 ptlogin 码（QQ 码），不用 QQ 音乐码。
    /// 主路（QQ 音乐码）失败时也可从这里手动切过去。
    func startQQPtloginLogin() {
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        self.source = .qq
        cookieJar = [:]
        Task { @MainActor in
            self.state = .loadingKey
            self.sameDeviceNote = nil
            self.statusDetail = "正在生成二维码…"
            self.qqShowingPtlogin = true
        }
        pollTask = Task {
            await previous?.value
            if Task.isCancelled { return }
            await self.qqPtloginFlow()
        }
    }

    /// QQ 同机登录交接与 SDK 入口见下方（saveQRAndOpenQQMusicApp / qqSDKLogin）。

    /// 同机登录交接：把当前二维码存相册，再打开目标 App（轮询继续跑，用户在目标 App 的
    /// 扫一扫里从相册选这张二维码、点确认，轮询收到成功即存会话）。
    /// 做法照安卓本家 LoginQrHandoffKt.saveQrAndOpenApp：存相册 → 打开 App → 提示“在扫一扫
    /// 中选择相册”。
    /// 注意：QQ App 自己的扫一扫会拦截相册识别登录二维码（v3 真机证实），所以 QQ 这边开的
    /// 是 QQ 音乐 App（com.tencent.qqmusic），不是 QQ。
    /// v34（ITEM 1）：saveQRAndOpenNeteaseApp 已删（网易扫码流程
    /// 整体删除，只剩官网登录页；它只被旧扫码页的网易按钮调用）。

    /// QQ 同机登录交接：存二维码到相册，打开 QQ 音乐 App，在它的扫一扫里从相册选图确认。
    /// 安卓本家对 QQ 登录同样提供这条交接（QqAccountScreenKt，目标含 com.tencent.qqmusic）；
    /// v3 在 QQ App 里走相册被拦截，但 QQ 音乐的扫一扫尚未在 iOS 上试过——v7 先走这条，
    /// 若 QQ 音乐也拦截，则只剩 QQ SDK 一键登录（见下方 qqSDKLogin）。
    func saveQRAndOpenQQMusicApp() {
        saveCurrentQRAndOpenApp(appName: "QQ音乐", schemes: ["qqmusic://"])
    }

    private func saveCurrentQRAndOpenApp(appName: String, schemes: [String]) {
        guard case .waitingForScan(let image, _) = state else { return }
        Task { @MainActor in self.sameDeviceNote = "正在保存二维码到相册…" }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }) { [weak self] success, _ in
            guard let self else { return }
            Task { @MainActor in
                if !success {
                    self.sameDeviceNote = "二维码保存失败，请截屏保存二维码，再打开\(appName)扫一扫从相册选图。"
                }
                // 保存成功与否都尝试打开 App（失败时用户可用截屏的那张）。
                for scheme in schemes {
                    if let url = URL(string: scheme),
                       UIApplication.shared.canOpenURL(url) {
                        UIApplication.shared.open(url)
                        self.sameDeviceNote = "二维码已保存到相册。请在\(appName)里打开扫一扫 → 相册 → 选这张二维码 → 点确认登录。"
                        return
                    }
                }
                self.sameDeviceNote = "没找到\(appName)，请用另一台设备的\(self.source.displayName)扫一扫扫这个二维码。"
            }
        }
    }

    // MARK: - QQ SDK 一键登录（预留接入点，v7 未接通）
    // 同机登录的正统做法（腾讯官方流程，见 V7-NOTES.md 诊断 2）：用户在 open.qq.com 注册
    // 开发者、建应用，拿 appid → 工程引入 TencentOpenAPI SDK → Info.plist 的 URL Types 加
    // `tencent<appid>`（如 tencent1104903684，v7 已放占位 tencent0000000000，拿到 appid 后替换），
    // LSApplicationQueriesSchemes 加 mqq、mqqapi、mqqOpensdkSSoLogin 等 → App 入口
    // （JuheMusicApp.swift 的 .onOpenURL）接回调 → 调 TencentOAuth authorize 拿
    // accessToken/openId。v7 未做（无 appid，且 SDK 引入要改构建，本机无法验证）。
    // 启用条件：用户给出 appid + 把 TencentOpenAPI SDK 加进工程；成功后把 accessToken/openId
    // 换成 p_skey/uin 会话后调用 qqSaveSession 存会话（与扫码流程同格式）。
    // 在此之前，QQ 同机登录只走“保存二维码并打开 QQ 音乐 App”（见 saveQRAndOpenQQMusicApp）；
    // 若 QQ 音乐的扫一扫也拦截相册识别，则 QQ 同机只剩 SDK 这条路。
    func qqSDKLogin() {
        // 未接通：没有 appid 与 TencentOpenAPI SDK，调了也没用。见上方注释的启用条件。
        Task { @MainActor in
            self.statusDetail = "QQ 一键登录尚未开通：需先在 open.qq.com 注册应用拿到 appid，再接入 QQ SDK。"
        }
    }

    /// 按 cookieJar 里的 Cookie 存 QQ 会话（扫码登录用）。
    /// v21：QQ 音乐扫码路径额外带 encryptUin 与 Login 响应原样 loginType——
    /// 用户数据接口（每日推荐 / 我喜欢）的硬前提，见 qqMusicQRLogin。
    /// ptlogin 兜底路径没有这两个值，保持 nil（收藏会提示重新登录）。
    /// v82：尾加 accountID / credential 两个带默认值的参数（网页收割路
    /// 专用重载）——给了就用给的（收割 uin 与按优先级序拼好的整串），
    /// 没给逐字走旧路（cookieJar 取 uin、cookieHeader 拼串），扫码各
    /// 调用点零改动。
    private func qqSaveSession(
        nickname: String?, encryptUin: String? = nil, loginType: Int? = nil,
        uin: String? = nil, musicKey: String? = nil,
        accountID: String? = nil, credential: String? = nil
    ) async {
        let resolvedAccountID = accountID ?? cookieJar["uin"] ?? ""
        guard !resolvedAccountID.isEmpty else {
            return fail("登录成功，但没拿到账号信息，请重试")
        }
        let resolvedCredential = credential
            ?? Self.cookieHeader(from: cookieJar)
        var session = MusicSession(
            source: .qq, accountID: resolvedAccountID, server: nil,
            provider: "qqmusic", revision: 0,
            credential: resolvedCredential.isEmpty
                ? nil : resolvedCredential,
            expiresAt: nil, displayName: nickname
        )
        session.qqEncryptUin = encryptUin
        session.qqLoginType = loginType
        // v24：uin / musickey 直存专用字段（vkey 的 authst 只认字段，
        // 不再从 credential 反解，见 SessionStore 字段注释）。
        session.qqUin = uin
        session.qqMusicKey = musicKey
        sessionStore.save(session)
        // v86：encryptUin 顺手存进按账号保险库——扫码路（QQ 音乐
        // 码）是唯一带 enc 落盘的入口，ptlogin 路 enc 恒 nil 不写；
        // 网页收割路若经继承/保险库回填带值落盘，同在此回写（幂
        // 等）。保险库独立于会话槽，退出登录也不清（见
        // QQEncryptUinVault 注释）。
        if let encryptUin, !encryptUin.isEmpty {
            QQEncryptUinVault.store(
                uin: resolvedAccountID, encryptUin: encryptUin,
                loginType: loginType)
        }
        await MainActor.run { self.state = .success }
    }

    // MARK: - QQ：QQ 音乐 App 扫码（主路，v11）+ ptlogin2 扫码（兜底）

    /// v19 诊断：把一行推送摘要追加到 qqDebugLog（只留最后 6 行）。
    /// 只从主线程调用（qqLoginFlow 的 onDebug 闭包里已切 MainActor）。
    private func appendQQDebugLine(_ line: String) {
        var lines = qqDebugLog.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        lines.append(line)
        if lines.count > 6 { lines.removeFirst(lines.count - 6) }
        qqDebugLog = lines.joined(separator: "\n")
    }

    /// v11 主路：QQ 音乐 App 扫码（安卓 createMusicAppQr / checkMusicAppQr 原样）。
    /// 流程：musicu.fcg CreateQRCode 取 QQ 音乐码图 → MQTT 订阅等授权 → Login 换会话。
    /// ptlogin 码已被腾讯拒（QQ 扫了确认后报“登录暂时不可用”；QQ 音乐扫了跳 QQ 安卓下载），
    /// 所以主路走 QQ 音乐码；若取码失败或 MQTT 连不上，兜底走 ptlogin 码（qqPtloginFlow）。
    /// 外层：二维码过期/超时自动刷新，最多 6 张码。
    private func qqLoginFlow() async {
        var musicQRFailedEarly = false
        /// v14：QQ 音乐码失败的具体原因（取码 HTTP 码/解析失败/MQTT 原因），兜底时写进
        /// 状态文案，不再静默回落——用户要知道是哪一步、为什么失败。
        var musicQRFailReason: String?
        for _ in 0..<6 {
            if Task.isCancelled { return }
            // 1. CreateQRCode 取 QQ 音乐码（图 + qrcodeID）。
            let created: (qrcodeID: String, image: UIImage)?
            do {
                guard let createRequest = try? SourceEndpoints.qqMusicQRCreateRequest() else {
                    musicQRFailedEarly = true
                    musicQRFailReason = "请求构造失败"
                    break
                }
                let (data, response) = try await urlSession.data(for: createRequest)
                guard let http = response as? HTTPURLResponse else {
                    musicQRFailedEarly = true
                    musicQRFailReason = "无 HTTP 响应"
                    break
                }
                guard (200..<300).contains(http.statusCode) else {
                    musicQRFailedEarly = true
                    musicQRFailReason = "取码接口返回 HTTP \(http.statusCode)"
                    break
                }
                created = Self.parseMusicQRCreateResponse(data)
                if created == nil {
                    musicQRFailedEarly = true
                    musicQRFailReason = "取码响应解析失败（\(Self.qqCreateResponseSummary(data))）"
                    break
                }
            } catch {
                musicQRFailedEarly = true
                musicQRFailReason = "取码网络异常：\(error.localizedDescription)"
                break
            }
            guard let (qrcodeID, qrImage) = created else { musicQRFailedEarly = true; break }
            await MainActor.run {
                self.state = .waitingForScan(image: qrImage, key: qrcodeID)
                self.qqShowingPtlogin = false
                self.statusDetail = "用 QQ 音乐 App 扫码登录（等待扫码，过期自动换一张）…"
            }
            // 2. MQTT 等授权（单张码 5 分钟）。
            do {
                let auth = try await QQMusicQRSubscription().waitForAuthorization(
                    qrcodeID: qrcodeID, timeout: 300,
                    onScanned: { [weak self] in
                        Task { @MainActor in
                            self?.state = .scanned
                            self?.statusDetail = "已扫码，等待在手机上点确认…"
                        }
                    },
                    onDebug: { [weak self] line in
                        // v19 诊断：把订阅/推送摘要追加到 qqDebugLog，扫码页小字显示。
                        Task { @MainActor in
                            self?.appendQQDebugLine(line)
                        }
                    }
                )
                // 3. Login 换会话。
                await MainActor.run { self.statusDetail = "已确认，正在保存会话…" }
                if await qqMusicQRLogin(musicId: auth.musicId, qrCodeID: qrcodeID, token: auth.token) {
                    return
                }
                // Login 失败：换一张码继续。
                continue
            } catch let error as QQMusicQRSubscription.SubscriptionError {
                switch error {
                case .connectFailed:
                    // MQTT 连不上（3 次重试后仍被拒，见 QQMusicQRSubscription）：这条路在
                    // 本机/网络下走不通，兜底 ptlogin，不再烧码。
                    musicQRFailReason = "MQTT 连接被拒（已重试 3 次）"
                    musicQRFailedEarly = true
                case .useAnotherServer, .serverMoved:
                    // 正常情况下 waitForAuthorization 内部已重试 3 次，走到这里说明 3 次
                    // 都被 0x9C/0x9D 拒。
                    musicQRFailReason = "MQTT 服务器重定向（3 次重试后仍被拒）"
                    musicQRFailedEarly = true
                case .subscribeFailed:
                    musicQRFailReason = "MQTT 订阅失败"
                    musicQRFailedEarly = true
                case .authorizationFailed:
                    // v18：QQ 音乐拒绝了扫码确认（服务端 type=loginFailed 推送）：
                    // 这条路走不通，兜底 ptlogin 并把原因显示出来，不再卡在“已扫码”。
                    musicQRFailReason = "QQ音乐扫码授权失败"
                    musicQRFailedEarly = true
                case .timedOut, .disconnected:
                    // 超时/断开：换一张码继续。
                    continue
                }
                if musicQRFailedEarly { break }
            } catch {
                // 握手抛非 SubscriptionError（如网络层 URLError）：这条路在本机走不通，
                // 直接兜底 ptlogin，不再换码重试烧码；取消时外层会 return。
                if Task.isCancelled { return }
                musicQRFailReason = "MQTT 异常：\(error.localizedDescription)"
                musicQRFailedEarly = true
                break
            }
        }
        if Task.isCancelled { return }
        if musicQRFailedEarly {
            // v13：QQ 音乐码没取到/连不上才走到这里——明确告诉用户现在显示的是哪张码，
            // 别让他拿着 ptlogin 码去 QQ 音乐扫（会跳下载页）。文案由扫码页的 qqShowingPtlogin 换。
            // v14：附上具体失败原因，不再静默回落。先取到 let 再进 MainActor 闭包，
            // 不直接捕获可变的局部 var。
            let failReason = musicQRFailReason
            await MainActor.run {
                self.qqShowingPtlogin = true
                self.statusDetail = "QQ 音乐码获取失败\(failReason.map { "（\($0)）" } ?? "")，已显示 QQ 扫码（旧）"
            }
            await qqPtloginFlow()
        } else {
            await MainActor.run { self.state = .expired }
        }
    }

    /// v14：CreateQRCode 响应解析失败时的诊断摘要——只取顶层 code/ret，不打整段
    /// 响应（码图是几十 KB 的 base64，不能进文案/日志）。
    private static func qqCreateResponseSummary(_ data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "响应不是 JSON"
        }
        if let req = json["music.login.LoginServer.CreateQRCode"] as? [String: Any],
           let code = req["code"] as? Int {
            return "CreateQRCode code=\(code)"
        }
        if let code = json["code"] as? Int { return "code=\(code)" }
        if let ret = json["ret"] as? Int { return "ret=\(ret)" }
        return "无 code 字段"
    }

    /// 解析 CreateQRCode 响应。v13：响应对象先按安卓同款键名
    /// "music.login.LoginServer.CreateQRCode" 找，再兼容 v11 的 req_0；code 非 0 即拒单，
    /// 不再往下找；严格路径（data.qrcodeID / qrcode）找不到时，按安卓 firstText 在整棵
    /// JSON 树里递归找（服务端包法变化时兜底）。qrcodeID 非空、不含 /+#（安卓同款校验）。
    private static func parseMusicQRCreateResponse(_ data: Data) -> (qrcodeID: String, image: UIImage)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let reqObject = (json["music.login.LoginServer.CreateQRCode"] as? [String: Any])
            ?? (json["req_0"] as? [String: Any])
        if let reqObject, let code = reqObject["code"] as? Int, code != 0 { return nil }
        // 1. 严格路径：data.qrcodeID / qrcode。
        if let reqObject,
           let reqData = reqObject["data"] as? [String: Any],
           let qrcodeID = reqData["qrcodeID"] as? String, !qrcodeID.isEmpty,
           !qrcodeID.contains("/"), !qrcodeID.contains("+"), !qrcodeID.contains("#"),
           let qrcode = reqData["qrcode"] as? String,
           let image = Self.qrImage(from: qrcode) {
            return (qrcodeID, image)
        }
        // 2. 兜底：按安卓 firstText 在整棵 JSON 树里递归找。
        guard let qrcodeID = firstText(in: json, key: "qrcodeID"), !qrcodeID.isEmpty,
              !qrcodeID.contains("/"), !qrcodeID.contains("+"), !qrcodeID.contains("#"),
              let qrcode = firstText(in: json, key: "qrcode"),
              let image = Self.qrImage(from: qrcode) else { return nil }
        return (qrcodeID, image)
    }

    /// 在 JSON 树里递归找第一个名为 key 的 String 值（对标安卓 firstText）。
    private static func firstText(in json: Any, key: String) -> String? {
        if let dict = json as? [String: Any] {
            if let value = dict[key] as? String { return value }
            for value in dict.values {
                if let found = firstText(in: value, key: key) { return found }
            }
        } else if let array = json as? [Any] {
            for value in array {
                if let found = firstText(in: value, key: key) { return found }
            }
        }
        return nil
    }

    /// qrcode 字段是 data:image/png;base64,…，逗号后 Base64 解码即码图；
    /// 容忍空白字符（服务端换行时严格解码会失败）。
    private static func qrImage(from qrcode: String) -> UIImage? {
        let base64 = qrcode.split(separator: ",", maxSplits: 1).last.map(String.init) ?? qrcode
        guard let pngData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let image = UIImage(data: pngData) else { return nil }
        return image
    }

    /// Authorized 后调 Login 换会话：响应 req_0.data 即 DirectCredential 字段
    ///（musicid / musickey / encryptUin / loginType / openid / refresh_token / access_token /
    /// expired_at / unionid / refresh_key），按安卓 qqAuthCookieHeader 同款拼进 cookieJar，
    /// 再走现有 qqSaveSession 存会话。成功返回 true。
    private func qqMusicQRLogin(musicId: Int64, qrCodeID: String, token: String) async -> Bool {
        guard let request = try? SourceEndpoints.qqMusicQRLoginRequest(
            musicId: musicId, qrCodeID: qrCodeID, token: token
        ) else { return false }
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  // v13：响应键名与请求体一致，先按模块键名、再兼容 req_0。
                  let req = (json["music.login.LoginServer.Login"] as? [String: Any])
                      ?? (json["req_0"] as? [String: Any]),
                  (req["code"] as? Int) == 0,
                  let reqData = req["data"] as? [String: Any] else { return false }
            captureCookies(from: http)
            let musicIdString = (reqData["musicid"] as? Int).map(String.init)
                ?? (reqData["musicid"] as? String)
                ?? (reqData["str_musicid"] as? String)
                ?? ""
            let musicKey = (reqData["musickey"] as? String) ?? ""
            guard !musicIdString.isEmpty, !musicKey.isEmpty else { return false }
            // v21：Cookie 罐改按安卓 qqAuthCookieHeader 同款拼装（v20 之前存的是
            // Login 响应原样 login_type，与安卓映射值可能正好相反，用户数据接口
            // 可能因此被拒）。同时把 v20 丢弃的 encryptUin 存进会话——DissInfo
            // 的 enc_host_uin 就是它，缺了它安卓直接报「凭证缺少加密账号标识」，
            // 这正是登录后每日推荐/我喜欢加载不出来的根因之一。
            let loginType = reqData["loginType"] as? Int
            let encryptUin = (reqData["encryptUin"] as? String) ?? ""
            let openId = (reqData["openid"] as? String) ?? ""
            let refreshToken = (reqData["refresh_token"] as? String) ?? ""
            let unionId = (reqData["unionid"] as? String) ?? ""
            cookieJar["uin"] = musicIdString
            cookieJar["qqmusic_uin"] = musicIdString
            cookieJar["qm_keyst"] = musicKey
            cookieJar["qqmusic_key"] = musicKey
            if loginType == 1 {
                // 安卓微信分支：login_type=2 + wxuin（"o" + uin 左补 0 至 10 位）。
                cookieJar["login_type"] = "2"
                let padding = String(repeating: "0", count: max(0, 10 - musicIdString.count))
                cookieJar["wxuin"] = "o" + padding + musicIdString
                if !openId.isEmpty { cookieJar["wxopenid"] = openId }
                if !unionId.isEmpty { cookieJar["wxunionid"] = unionId }
                if !refreshToken.isEmpty { cookieJar["wxrefresh_token"] = refreshToken }
            } else {
                // 安卓 QQ 分支：login_type=1 + psrf_qqopenid / psrf_qqrefresh_token。
                cookieJar["login_type"] = "1"
                if !openId.isEmpty { cookieJar["psrf_qqopenid"] = openId }
                if !refreshToken.isEmpty { cookieJar["psrf_qqrefresh_token"] = refreshToken }
            }
            cookieJar["psrf_musickey_createtime"] =
                String(Int(Date().timeIntervalSince1970))
            // v86（设计变更·统一 QQ 登录）：扫码登录是唯一 QQ
            // 登录，设置页必须显示昵称——Login 回包自带 nick
            // 优先，没有就用刚拼好的 Cookie 罐拉一次资料页。
            var scanNickname = (reqData["nick"] as? String)
                ?? (reqData["nickname"] as? String)
            if (scanNickname ?? "").isEmpty {
                scanNickname = await qqProfileNickname(
                    uin: musicIdString, musicKey: musicKey,
                    credential: Self.cookieHeader(from: cookieJar))
            }
            await qqSaveSession(
                nickname: scanNickname,
                encryptUin: encryptUin.isEmpty ? nil : encryptUin,
                loginType: loginType,
                uin: musicIdString,
                musicKey: musicKey
            )
            return await MainActor.run { self.state == .success }
        } catch {
            return false
        }
    }

    // MARK: - QQ：ptlogin2 扫码（兜底）

    /// ptqrshow 取二维码图 + qrsig → 轮询 ptqrlogin → 成功后跟跳转、check_sig，收 Cookie。
    /// 参数全部按 QqDirectMusicClient.smali 核实；ptqrlogin 本机实测曾被网关 403，真机待验证。
    /// v3：二维码过期后自动刷新（不再停在“已过期”让用户点重试），单次轮询失败只当网络抖动、
    /// 连续 5 次失败才报失败；同机登录见扫码页的“保存二维码并打开 QQ 音乐 App”（相册交接，v7）。
    private func qqPtloginFlow() async {
        // 外层：二维码过期自动刷新，最多 6 张码（约 18 分钟有效窗口）。
        for _ in 0..<6 {
            if Task.isCancelled { return }
            // 1. 取码：返回 PNG 二维码 + qrsig Cookie。
            guard let qrshowURL = URL(string:
                "https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=0.\(Int.random(in: 100_000...999_999))"
            ) else {
                return fail("二维码获取失败，请重试")
            }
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
                self.qqShowingPtlogin = true
                self.statusDetail = "等待扫码（轮询中，二维码过期会自动换一张）…"
            }

            // 2. 轮询 ptqrlogin（每 2 秒一次，单张码最多 150 次 ≈ 5 分钟，给相册交接留足时间）。
            var consecutiveFailures = 0
            pollLoop: for _ in 0..<150 {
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
        guard var components = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin") else {
            return .failed("登录暂时不可用，请重试")
        }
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

    // MARK: - 网易：官网登录页收割（v33 路线，v34 起唯一路线）

    // v34（ITEM 1）：原「官方直连扫码」整段（neteaseLoginFlow /
    // neteaseLoginRun / 中继·PC·网页三路构造与轮询 / 路径记录 /
    // 手动次选入口）已删除——真机定版扫码构造各路终局 8821、
    // 中继依赖的服务器数据库故障，唯一实证成功的是官网登录页
    // 收割（neteaseAcceptWebLoginCookies，下方）。保留：持久罐
    // NeteaseCookieJar、neteaseFetchAccountProfile、EAPI/WEAPI
    // 构造与 neteaseFinishLogin 落盘状态机（官网路线在用）。

    /// v29（审计 §1.3/G2）：803 缺 profile 时的补调——以 WEB 编码
    /// （WEAPI，csrf 取持久罐 __csrf、Cookie 头带全罐）调
    /// /api/w/nuser/account/get，profile 取 userId/nickname，
    /// profile 再缺时 uid 兜底看 account.id。响应 Set-Cookie 照常
    /// 入罐。失败返回 nil：落盘走 neteaseFinishLogin 的 MUSIC_U
    /// 兜底，不阻断登录成功。
    private func neteaseFetchAccountProfile() async -> (uid: String?, nickname: String?)? {
        guard let request = neteaseWEAPIRequest(
            apiPath: "/api/w/nuser/account/get", payload: [:]
        ) else { return nil }
        guard let (data, response) = try? await urlSession.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        captureCookies(from: http)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let profile = json["profile"] as? [String: Any]
        let account = json["account"] as? [String: Any]
        var uid: String? = nil
        if let value = profile?["userId"] as? Int { uid = String(value) }
        if uid == nil, let value = profile?["uid"] as? Int { uid = String(value) }
        if uid == nil { uid = profile?["userId"] as? String }
        if uid == nil { uid = profile?["uid"] as? String }
        if uid == nil, let value = account?["id"] as? Int { uid = String(value) }
        if uid == nil { uid = account?["id"] as? String }
        return (uid, profile?["nickname"] as? String)
    }

    /// 组装一条网易 EAPI 请求：URL 为 interfacepc + "eapi/" + apiPath 去掉 "/api/" 前缀；
    /// body 只发 params=<EAPI 密文>；头按安卓 transport 原样加（Accept、Referer、桌面 Chrome UA、
    /// Cookie 罐）。requestId 每次现算（<毫秒>_<1000–9999>）。
    /// v11：主路 headerBusiness 传 [:]（安卓 header 只有 8 个标准字段，不含业务参数）；
    /// 兜底传业务参数（unikey: {type: "3"}；client/login: {key, type: "3"}，即旧 iOS 做法）。
    private func neteaseEAPIRequest(
        apiPath: String, payload: [String: Any], headerBusiness: [String: String], deviceId: String
    ) -> URLRequest? {
        guard apiPath.hasPrefix("/api/") else { return nil }
        let urlPath = String(apiPath.dropFirst("/api/".count))
        guard let url = URL(string: "https://interfacepc.music.163.com/eapi/" + urlPath) else { return nil }
        let requestId = "\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))"
        guard let params = NeteaseEAPI.params(
            path: apiPath, payload: payload, headerBusiness: headerBusiness,
            deviceId: deviceId, requestId: requestId,
            cookies: neteaseJar
        ) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue(NeteaseEAPI.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        let cookie = Self.cookieHeader(from: neteaseJar)
        if !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = "params=\(params)".data(using: .utf8)
        return request
    }

    /// 组装一条网易 WEAPI 请求（v23 工作流 G）：URL 为 music.163.com +
    /// "weapi/" + apiPath 去掉 "/api/" 前缀；body 为表单
    /// params=<WEAPI 密文>&encSecKey=<RSA hex>；头与 EAPI 同款
    /// （Accept、Referer、桌面 Chrome UA、Cookie 罐）。csrf_token 取 Cookie
    /// 罐里的 __csrf（没有则 ""，与安卓 transport 的 WEB 编码一致）。
    private func neteaseWEAPIRequest(
        apiPath: String, payload: [String: Any]
    ) -> URLRequest? {
        guard apiPath.hasPrefix("/api/") else { return nil }
        let urlPath = String(apiPath.dropFirst("/api/".count))
        guard let url = URL(string: "https://music.163.com/weapi/" + urlPath) else { return nil }
        guard let pair = NeteaseWEAPI.params(
            payload: payload, csrf: neteaseJar["__csrf"] ?? ""
        ) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue(NeteaseEAPI.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        let cookie = Self.cookieHeader(from: neteaseJar)
        if !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encodedParams = pair.params.addingPercentEncoding(
            withAllowedCharacters: allowed
        ) ?? pair.params
        request.httpBody = "params=\(encodedParams)&encSecKey=\(pair.encSecKey)"
            .data(using: .utf8)
        return request
    }

    private func neteaseFinishLogin(uid: String?, nickname: String?) async {
        // client/login 的 803 可能只给 cookie 不给 profile；有 MUSIC_U 就算登录成功，
        // accountID 兜底用 "netease"。
        let accountID: String
        if let uid, !uid.isEmpty {
            accountID = uid
        } else if neteaseJar["MUSIC_U"] != nil {
            accountID = "netease"
        } else {
            return fail("登录成功，但没拿到账号信息，请重试")
        }
        // v29：会话凭证 = 网易持久罐全量（安卓 acceptLogin 同款——
        // 803 的会话就是罐子本身，MUSIC_U 经 Set-Cookie 落在罐里）。
        let credential = Self.cookieHeader(from: neteaseJar)
        let session = MusicSession(
            source: .netease, accountID: accountID, server: nil,
            provider: "ncmbind", revision: 0,
            credential: credential.isEmpty ? nil : credential,
            expiresAt: nil, displayName: nickname
        )
        sessionStore.save(session)
        await MainActor.run { self.state = .success }
        // v90：登录成功全局提示——官网登录页在收割到
        // MUSIC_U 时已先行关页，校验落盘在这里才完成，
        // 不给浮层提示用户无从知道登没登上（v89 设备
        // 实证）。带昵称确认（无昵称只报成功）。
        if let nickname, !nickname.isEmpty {
            AppNotice.shared.show("网易云登录成功：\(nickname)")
        } else {
            AppNotice.shared.show("网易云登录成功")
        }
    }

    /// v33：官网页登录的收割入口（NeteaseWebLoginView 调用）。网页里
    /// 登录成功后，WKWebView 的 cookie 存储里会出现 MUSIC_U——把整批
    /// 163.com cookie 并入 v29 持久罐，再走既有 account/get 校验
    /// （neteaseFetchAccountProfile，WEAPI /api/w/nuser/account/get），
    /// 拿到 profile 就复用 neteaseFinishLogin 落盘（首页收藏/歌单/
    /// 播放随之解锁）。App 只收 cookie 结果，网页里输入的账号密码
    /// 验证码一概不经手。
    /// v34（ITEM 1）：网易自此只有这一条登录路线——原先记进「路径
    /// 记录」的调用与校验失败后亮回落按钮的分支随扫码/中继死代码
    /// 一并删除，失败文案直接写清原因与下一步。
    func neteaseAcceptWebLoginCookies(_ harvested: [String: String]) {
        NeteaseCookieJar.merge(harvested)
        guard let musicU = harvested["MUSIC_U"], !musicU.isEmpty else {
            // 还没登完（轮询会继续等下一次收割），不记失败、不改状态。
            return
        }
        // 已提交到这条路：停掉可能在跑的旧任务，免得它随后把状态覆盖掉。
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        pollTask = Task {
            await previous?.value
            if Task.isCancelled { return }
            let fetched = await self.neteaseFetchAccountProfile()
            if let fetched, let uid = fetched.uid, !uid.isEmpty {
                await self.neteaseFinishLogin(uid: uid, nickname: fetched.nickname)
            } else {
                await MainActor.run {
                    self.state = .failed("官网登录凭证校验未通过")
                    self.statusDetail = "网页里已经登录，但账号校验没过（account/get 没返回账号资料）。关掉本页、重新打开官网登录页再试一次。"
                }
            }
        }
    }


    // MARK: - QQ：网页收割备用登录（v82，移植设计 A）

    /// 收割登录分级（Mineradio 2.2.0 qqCookieHasLogin /
    /// qqCookieHasPlaybackLogin 同口径，设计单 A.2）：只有
    /// p_skey / skey 一类网页票据 = 半登录（loginOnly）；
    /// 拿到 qm_keyst 等播放级票据才算满（playback）。
    enum QQWebLoginGrade {
        case none, loginOnly, playback
    }

    /// 收割拼串的优先级序（Mineradio QQ_LOGIN_COOKIE_
    /// PRIORITY，设计单 A.1）：按此序在前拼 Cookie 串，
    /// 其余键排序随后。整串照存进会话 credential（我方
    /// QQ 栈从 credential 反解 musickey / login_type）。
    static let qqWebCookiePriority = [
        "uin", "qqmusic_uin", "wxuin", "login_type",
        "qm_keyst", "qqmusic_key", "p_skey", "skey",
        "psrf_qqopenid", "psrf_qqunionid", "psrf_qqaccess_token",
        "psrf_qqrefresh_token", "wxopenid", "wxunionid",
        "wxrefresh_token", "wxskey", "p_uin", "ptcz", "RK",
    ]

    /// 收割 uin 取值：login_type==2（微信）取 wxuin，否则
    /// uin ‖ qqmusic_uin ‖ wxuin ‖ p_uin；去非数字（微信
    /// wxuin 带 "o" 前缀一并剥掉）。
    static func qqWebUin(from harvested: [String: String]) -> String {
        let raw: String?
        if harvested["login_type"] == "2" {
            raw = harvested["wxuin"]
        } else {
            raw = harvested["uin"] ?? harvested["qqmusic_uin"]
                ?? harvested["wxuin"] ?? harvested["p_uin"]
        }
        return (raw ?? "").filter { $0 >= "0" && $0 <= "9" }
    }

    /// 分级判定：uin 非空是两级共同前提；playbackKey =
    /// qm_keyst ‖ qqmusic_key ‖ music_key ‖ wxskey；
    /// musicKey（登录级）再加 p_skey / skey / psrf_qq*
    /// token / wxrefresh_token（设计单 A.2 键集逐字）。
    static func qqWebGrade(
        of harvested: [String: String]
    ) -> QQWebLoginGrade {
        guard !qqWebUin(from: harvested).isEmpty else {
            return .none
        }
        func has(_ keys: [String]) -> Bool {
            keys.contains { !(harvested[$0] ?? "").isEmpty }
        }
        if has(["qm_keyst", "qqmusic_key", "music_key",
                "wxskey"]) {
            return .playback
        }
        if has(["qm_keyst", "qqmusic_key", "music_key",
                "p_skey", "skey", "psrf_qqaccess_token",
                "psrf_qqrefresh_token", "wxrefresh_token",
                "wxskey"]) {
            return .loginOnly
        }
        return .none
    }

    /// 按优先级序拼整串 Cookie（空值不收；优先级外的键
    /// 按名排序随后），与 Mineradio 的存盘串同法。
    static func qqWebCookieHeader(
        from harvested: [String: String]
    ) -> String {
        var parts: [String] = []
        var used: Set<String> = []
        for key in Self.qqWebCookiePriority {
            if let value = harvested[key], !value.isEmpty {
                parts.append("\(key)=\(value)")
                used.insert(key)
            }
        }
        for key in harvested.keys.sorted() where !used.contains(key) {
            if let value = harvested[key], !value.isEmpty {
                parts.append("\(key)=\(value)")
            }
        }
        return parts.joined(separator: "; ")
    }

    /// 网页口 g_tk 标准算法：5381 起、逐字 hash +=
    /// (hash << 5) + code、末尾 & 0x7fffffff——与
    /// MusicSourceAPI.qqGTk 逐位一致（UInt64 溢出安全
    /// 写法，同 V50 口径）。注意本文件既有的 hash33 是
    /// ptlogin 专用（h=0 起、喂 qrsig，见 qqPollOnce），
    /// 两者种子不同、不可混用。
    static func qqWebGTk(_ musicKey: String) -> String {
        var hash: UInt64 = 5381
        for scalar in musicKey.unicodeScalars {
            hash = hash &+ ((hash &<< 5) &+ UInt64(scalar.value))
        }
        return String(hash & 0x7fffffff)
    }

    /// v86（设计变更·统一 QQ 登录）：扫码登录后拉账号昵称
    /// （fcg_get_profile_homepage，与收割校验同口径），让设置
    /// 页显示昵称而不是裸 uin。失败/无昵称返回 nil，调用方
    /// 退回旧行为（显示 uin），绝不因拉昵称失败挡住登录。
    private func qqProfileNickname(
        uin: String, musicKey: String, credential: String
    ) async -> String? {
        var components = URLComponents(
            string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")
        components?.queryItems = [
            URLQueryItem(name: "cid", value: "205360838"),
            URLQueryItem(name: "userid", value: uin),
            URLQueryItem(name: "reqfrom", value: "1"),
            URLQueryItem(name: "g_tk", value: Self.qqWebGTk(musicKey)),
            URLQueryItem(name: "loginUin", value: uin),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(credential, forHTTPHeaderField: "Cookie")
        request.setValue(QQDevice.userAgent,
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await urlSession
                .data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any],
              json["code"] as? Int != 1000,
              json["result"] as? Int != 301,
              let creator = (json["data"] as? [String: Any])?["creator"]
                as? [String: Any],
              let nick = creator["nick"] as? String,
              !nick.isEmpty else { return nil }
        return nick
    }

    /// v82：QQ 网页收割的落盘入口（QQWebLoginView 调用）。
    /// 照 neteaseAcceptWebLoginCookies 的形态：本地分级门
    /// （只收播放级，半登录绝不落盘覆盖旧会话）→ 停旧任务
    /// → 在线校验（fcg_get_profile_homepage，设计单 A.3）
    /// → qqSaveSession 落盘 → 状态机变 success。校验不过
    /// 一律不落盘：失败态写清原因，返回 false 让登录页留
    /// 橙字提示、继续轮询等下一批 Cookie。
    /// encryptUin / loginType 收割拿不到：同账号旧会话
    /// （扫码登录留下的）有值时继承——两者都是账号级稳定
    /// 值、不随登录方式变（设计单 A.4 对策）；账号不同
    /// 不继承。
    func qqAcceptWebLoginCookies(
        _ harvested: [String: String]
    ) async -> Bool {
        guard Self.qqWebGrade(of: harvested) == .playback else {
            return false
        }
        let uin = Self.qqWebUin(from: harvested)
        guard !uin.isEmpty else { return false }
        // 已提交到这条路：停掉可能在跑的扫码任务，免得它
        // 随后把状态覆盖掉（neteaseAccept 同款）。
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        await previous?.value
        if Task.isCancelled { return false }
        self.source = .qq
        let credential = Self.qqWebCookieHeader(from: harvested)
        let musicKey = [harvested["qm_keyst"],
                        harvested["qqmusic_key"],
                        harvested["music_key"],
                        harvested["wxskey"]]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        let gTk = musicKey.map(Self.qqWebGTk) ?? "5381"
        var components = URLComponents(
            string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")
        components?.queryItems = [
            URLQueryItem(name: "cid", value: "205360838"),
            URLQueryItem(name: "userid", value: uin),
            URLQueryItem(name: "reqfrom", value: "1"),
            URLQueryItem(name: "g_tk", value: gTk),
            URLQueryItem(name: "loginUin", value: uin),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        guard let url = components?.url else { return false }
        var request = URLRequest(url: url)
        request.setValue(credential, forHTTPHeaderField: "Cookie")
        request.setValue(QQDevice.userAgent,
                         forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let (rawData, response) = try await urlSession
                .data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                await MainActor.run {
                    self.state = .failed("网页登录校验未通过")
                    self.statusDetail = "网页里已完成登录，但账号校验请求没成功（网络或服务异常）。请确认网络正常，再点一次检测。"
                }
                return false
            }
            data = rawData
        } catch {
            if Task.isCancelled { return false }
            await MainActor.run {
                self.state = .failed("网页登录校验未通过")
                self.statusDetail = "网页里已完成登录，但账号校验请求没成功（网络或服务异常）。请确认网络正常，再点一次检测。"
            }
            return false
        }
        guard let json = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any] else {
            await MainActor.run {
                self.state = .failed("网页登录校验未通过")
                self.statusDetail = "网页里已完成登录，但账号校验回包解析不了。请再点一次检测。"
            }
            return false
        }
        let code = json["code"] as? Int
        let resultCode = json["result"] as? Int
        let creator = (json["data"] as? [String: Any])?["creator"]
            as? [String: Any]
        let nickname = creator?["nick"] as? String
        // code==1000 / result==301 = 资料不可用（会话异常，
        // 设计单 A.3）；code 非 0 且连昵称都没有，同按未过
        // 处理——宁可不落盘，也不存一份没验过的会话。
        if code == 1000 || resultCode == 301
            || ((code ?? 0) != 0 && (nickname ?? "").isEmpty) {
            await MainActor.run {
                self.state = .failed("网页登录校验未通过")
                self.statusDetail = "网页里已完成登录，但账号校验没过（服务器没返回账号资料，会话可能异常）。请确认网页里登录的是你的 QQ 账号，再点一次检测。"
            }
            return false
        }
        // 同账号旧会话继承 encryptUin / loginType（账号级
        // 稳定值）；账号不同绝不串。
        var inheritedEncryptUin: String? = nil
        var inheritedLoginType: Int? = nil
        if let old = sessionStore.session(for: .qq),
           old.accountID == uin {
            inheritedEncryptUin = old.qqEncryptUin
            inheritedLoginType = old.qqLoginType
        }
        // v86：旧会话没继承到（用户可能先退出再网页登录、继承
        // 源已毁，v85 设备定因）→ 再查按账号保险库（扫码登录
        // 时存的账号级备份，同 uin 才回填）。
        if inheritedEncryptUin == nil,
           let vault = QQEncryptUinVault.entry(forUin: uin) {
            inheritedEncryptUin = vault.encryptUin
            if inheritedLoginType == nil {
                inheritedLoginType = vault.loginType
            }
        }
        await qqSaveSession(
            nickname: nickname,
            encryptUin: inheritedEncryptUin,
            loginType: inheritedLoginType,
            uin: uin,
            musicKey: [harvested["qm_keyst"],
                       harvested["qqmusic_key"]]
                .compactMap { $0 }
                .first { !$0.isEmpty },
            accountID: uin,
            credential: credential
        )
        return true
    }

    // MARK: - 酷狗：官网登录页收割（v83，移植设计 B.1.1）

    /// v83：酷狗官网收割的落盘入口（KugouWebLoginView 调用）。
    /// 校验口径照 Mineradio acceptOfficialLoginCookie 的酷狗
    /// 路：本地门（extractKugouAuth.loggedIn）+ 资料组装
    /// （昵称自复合 cookie 的 NickName 解码）——Mineradio 对
    /// 酷狗本就不做在线校验请求，一期不另加网关探活（歌单
    /// 口探活属二期收藏面）。未达登录级绝不落盘。
    /// 分级落盘（设计 B.2）：
    /// - 播放级（userid + token）：完整会话，state 变
    ///   .success；
    /// - 仅登录级（半登录）：同样落盘并标 partial——移动 /
    ///   Web 两路取址不依赖 token，半登录仍可搜可播免费
    ///   歌，statusDetail 注明收藏同步需完整登录；
    /// - 防降级覆盖：已有会话带 token 而新收割无 token →
    ///   不覆盖、回 false（不拿半登录盖掉完整会话）。
    /// mid 落盘规则：旧会话 kugouMid 优先 → 收割 kg_mid →
    /// 新生成 MD5(UUID)；已有值永不重掷（签名 key 与 mid
    /// 绑死）。token 轮换时同步刷新直存字段 kugouToken。
    func kugouAcceptWebLoginCookies(
        _ harvested: [String: String]
    ) async -> Bool {
        let credential = KugouClient.cookieHeader(from: harvested)
        let auth = KugouClient.extractAuth(cookieHeader: credential)
        guard auth.loggedIn, !auth.userid.isEmpty,
              auth.userid != "0" else {
            KugouClient.shared
                .noteLoginTap("web login fail guard")
            return false
        }
        let old = sessionStore.session(for: .kugou)
        if let oldToken = old?.kugouToken, !oldToken.isEmpty,
           auth.token.isEmpty {
            KugouClient.shared
                .noteLoginTap("web login blocked downgrade")
            // 防降级：完整会话在册，半登录收割不覆盖。
            await MainActor.run {
                self.statusDetail =
                    "已有完整登录在册，本次半登录（没拿到播放授权）没有覆盖它。"
            }
            return false
        }
        // 已提交到这条路：停掉可能在跑的旧任务，免得它随后
        // 把状态覆盖掉（neteaseAccept / qqAccept 同款）。
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        await previous?.value
        if Task.isCancelled { return false }
        self.source = .kugou
        let mid: String
        if let oldMid = old?.kugouMid, !oldMid.isEmpty {
            mid = oldMid
        } else if !auth.mid.isEmpty {
            mid = auth.mid
        } else {
            mid = KugouClient.md5Hex(UUID().uuidString)
        }
        var session = MusicSession(
            source: .kugou, accountID: auth.userid, server: nil,
            provider: "kugouweb", revision: 0,
            credential: credential.isEmpty ? nil : credential,
            expiresAt: nil,
            displayName: auth.nickname.isEmpty ? nil : auth.nickname
        )
        session.kugouToken = auth.token.isEmpty ? nil : auth.token
        session.kugouMid = mid
        session.kugouDfid = auth.dfid
        sessionStore.save(session)
        // v132：网页备选落盘也记 kg-login——与短信路
        // 区分，截图一眼定音走了哪条路（网页 token
        // 不能续期，过期标记不清除）。
        KugouClient.shared.noteLoginTap(
            "web login saved provider=kugouweb")
        let partial = !auth.playbackReady
        await MainActor.run {
            self.state = .success
            self.statusDetail = partial
                ? "酷狗已按半登录保存：可以搜索、播放免费歌曲；收藏同步需要完整登录（拿到播放授权），请稍后再打开登录页补全。"
                : nil
        }
        // v90：登录成功全局提示（同网易口径——落盘成功
        // 才报，半登录也如实报成功并在设置页留半登录说明）。
        if auth.nickname.isEmpty {
            AppNotice.shared.show("酷狗登录成功")
        } else {
            AppNotice.shared.show("酷狗登录成功：\(auth.nickname)")
        }
        return true
    }

    /// v131：酷狗 App 短信登录落盘（provider=
    /// "kugouapp"，token 为 app token 可 login_by_token
    /// 续期）。落盘后立即强制续期一次验通路（探针
    /// kg-auth 记结果）；验通路失败不回滚登录——
    /// token 已在手，收藏同步会再走续期重试路。
    func kugouAcceptAppLogin(
        _ result: KugouClient.KugouAppLoginResult
    ) async -> Bool {
        guard !result.token.isEmpty,
              !result.userid.isEmpty, result.userid != "0" else {
            KugouClient.shared
                .noteLoginTap("login save fail guard")
            return false
        }
        let credential = KugouClient.cookieHeader(from: [
            "token": result.token,
            "userid": result.userid,
            "kg_mid": result.mid,
            "kg_dfid": result.dfid,
            "NickName": result.nickname,
        ])
        let displayName = result.nickname.isEmpty
            ? "酷狗用户\(result.userid)" : result.nickname
        var session = MusicSession(
            source: .kugou, accountID: result.userid, server: nil,
            provider: "kugouapp", revision: 0,
            credential: credential,
            expiresAt: nil,
            displayName: displayName)
        session.kugouToken = result.token
        session.kugouMid = result.mid
        session.kugouDfid = result.dfid
        sessionStore.save(session)
        KugouClient.shared.noteLoginTap(
            "login saved provider=kugouapp")
        await MainActor.run {
            self.state = .success
            self.statusDetail = "酷狗短信登录成功（\(displayName)）"
        }
        AppNotice.shared.show("酷狗音乐登录成功")
        // 立即验通路：force 跳过 30 秒抑制窗（冷启动
        // 刚续失败的场景正是要验的新 token）。
        let auth = KugouClient.auth(for: session)
        _ = await KugouClient.shared.refreshTokenOnce(
            auth: auth, session: session, force: true)
        return true
    }

    /// v140：汽水扫码登录成功（会话已由 SodaClient
    /// 校验落盘）——置成功态触发登录页自动关闭 +
    /// 全局提示，与其他平台同口径。
    func sodaAcceptLoginSuccess() {
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        self.source = .qishui
        let name = sessionStore.session(for: .qishui)?
            .displayName ?? ""
        Task { @MainActor in
            self.state = .success
            self.statusDetail = name.isEmpty
                ? "汽水音乐登录成功"
                : "汽水音乐登录成功（\(name)）"
        }
        AppNotice.shared.show(
            name.isEmpty ? "汽水音乐登录成功"
                : "汽水音乐登录成功：\(name)")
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


// v34（ITEM 1）：ServerAccountService 与 ServerLoginOutcome 已删
// ——服务器账号登录页（设置页整区 + 扫码页入口）随中继路线一并
// 退役，无任何引用。SessionStore 里的 serverAccount 存储字段
// 保留不动（数据层、界面不可见，删它要动 Codable 兼容）。
// 注意：其后的 URLSessionDelegate 扩展是 LoginService 本体的一部
// 分（captureCookies 被 QQ/网易流程共用），不在删除范围。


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

    /// v29：按响应域名分流——163.com 的 Set-Cookie 进网易持久罐，
    /// qq.com 的进 QQ 罐（cookieJar）；其余域名（中继 cm.bileizhen.top
    /// 等）的 Cookie 与两个平台都无关，不收。此前不分域名全进共用
    /// 罐，是两罐互相污染、且网易罐永远攒不热的一半成因。
    /// 解析走 NeteaseCookieJar.parseSetCookies（标准解析 + 头兜底，
    /// 与旧实现同款）。
    private func captureCookies(from response: HTTPURLResponse) {
        guard let url = response.url else { return }
        let parsed = NeteaseCookieJar.parseSetCookies(from: response)
        guard !parsed.isEmpty else { return }
        let host = url.host ?? ""
        if host.contains("163.com") {
            NeteaseCookieJar.merge(parsed)
        } else if host.contains("qq.com") {
            var jar = cookieJar
            for (name, value) in parsed { jar[name] = value }
            cookieJar = jar
        }
    }
}
