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
    /// v28 诊断：汽水登录诊断（guard 自检结论 + 轮询状态 + 过期提示），
    /// 扫码页小字显示——guard 是手工 DER 移植，自检失败要在真机上看得见。
    @Published private(set) var qishuiDiagnostic: String = ""
    /// v23（工作流 G）：网易当前登录路径名（"网页端" / "PC 端"），扫码页
    /// 明示——用户一眼能分辨这张码走的是哪条构造；网页端失败自动回落 PC 端。
    @Published private(set) var neteasePathName: String = ""
    /// v26（审计 B2）：网易登录逐路「路径记录」——每跑完一路追加一条
    /// （路径名 + 阶段 + HTTP 状态/终局 code + 服务端原文摘要），换路
    /// 不覆盖，扫码页小字整行显示。治 v25 的「静默回落」：中继路试了、
    /// 被 401 挡了、失败原因却被下一路的状态文案覆盖掉，无从定版。
    @Published private(set) var neteasePathAttempts: String = ""
    /// v26（审计 B）：没有服务器账号令牌时置位——扫码页据此明示
    /// 「需先登录服务器账号」并给出登录入口，不再静默回落 PC/网页。
    @Published private(set) var neteaseNeedsServerLogin = false
    /// v26（审计 B）：中继路未登成时置位——扫码页据此给出「改用
    /// PC 端 / 改用网页端」手动次选（PC/网页只作手动次选，
    /// 不再自动串联回落）。
    @Published private(set) var neteaseShowFallbackChoices = false
    /// 路径记录的原始条目（只由登录流程任务顺序追加，不跨线程并发写）。
    private var neteaseAttempts: [String] = []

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

    /// v10：换一个新的网易设备标识（设置页调用）。下次扫码登录即用新标识。
    func regenerateNeteaseDeviceID() {
        _ = NeteaseDeviceID.regenerate()
    }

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
        // 汽水不经任何罐子。
        if source == .qq { cookieJar = [:] }
        Task { @MainActor in
            self.state = .loadingKey
            self.sameDeviceNote = nil
            self.statusDetail = "正在生成二维码…"
            self.qqShowingPtlogin = false
            self.neteaseNeedsServerLogin = false
            self.neteaseShowFallbackChoices = false
            self.neteasePathAttempts = ""
        }
        switch source {
        case .qq:
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await self.qqLoginFlow()
            }
        case .netease:
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await self.neteaseLoginFlow()
            }
        case .qishui:
            pollTask = Task {
                await previous?.value
                if Task.isCancelled { return }
                await self.qishuiLoginFlow()
            }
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
    /// 扫一扫里从相册选这张二维码、点确认，key 走 802/803，轮询收到成功即存会话）。
    /// 做法照安卓本家 LoginQrHandoffKt.saveQrAndOpenApp：存相册 → 打开 App → 提示“在扫一扫
    /// 中选择相册”。网易（Soundiiz 文档亦同）与 QQ 音乐的扫一扫都支持从相册选图。
    /// 注意：QQ App 自己的扫一扫会拦截相册识别登录二维码（v3 真机证实），所以 QQ 这边开的
    /// 是 QQ 音乐 App（com.tencent.qqmusic），不是 QQ；cloudmusic://open?url= 只开站内网页，
    /// 到不了登录确认页（v5/v6 真机证实），v7 不再用它。
    func saveQRAndOpenNeteaseApp() {
        saveCurrentQRAndOpenApp(appName: "网易云音乐", schemes: ["cloudmusic://", "orpheus://"])
    }

    /// QQ 同机登录交接：存二维码到相册，打开 QQ 音乐 App，在它的扫一扫里从相册选图确认。
    /// 安卓本家对 QQ 登录同样提供这条交接（QqAccountScreenKt，目标含 com.tencent.qqmusic）；
    /// v3 在 QQ App 里走相册被拦截，但 QQ 音乐的扫一扫尚未在 iOS 上试过——v7 先走这条，
    /// 若 QQ 音乐也拦截，则只剩 QQ SDK 一键登录（见下方 qqSDKLogin）。
    func saveQRAndOpenQQMusicApp() {
        saveCurrentQRAndOpenApp(appName: "QQ音乐", schemes: ["qqmusic://"])
    }

    /// v28：汽水同机登录交接：存二维码到相册，打开抖音 App，在它的扫一扫里
    /// 从相册选图确认授权。scheme snssdk1128:// 是抖音主端（aid 1128）的
    /// 通用 scheme，douyin:// 兜底；两个都打不开时 saveCurrentQRAndOpenApp
    /// 的文案会兜底为用另一台设备扫（未真机验证，见 V28-NOTES）。
    func saveQRAndOpenDouyinApp() {
        saveCurrentQRAndOpenApp(appName: "抖音", schemes: ["snssdk1128://", "douyin://"])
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
    private func qqSaveSession(
        nickname: String?, encryptUin: String? = nil, loginType: Int? = nil,
        uin: String? = nil, musicKey: String? = nil
    ) async {
        let accountID = cookieJar["uin"] ?? ""
        guard !accountID.isEmpty else {
            return fail("登录成功，但没拿到账号信息，请重试")
        }
        let credential = Self.cookieHeader(from: cookieJar)
        var session = MusicSession(
            source: .qq, accountID: accountID, server: nil,
            provider: "qqmusic", revision: 0,
            credential: credential.isEmpty ? nil : credential,
            expiresAt: nil, displayName: nickname
        )
        session.qqEncryptUin = encryptUin
        session.qqLoginType = loginType
        // v24：uin / musickey 直存专用字段（vkey 的 authst 只认字段，
        // 不再从 credential 反解，见 SessionStore 字段注释）。
        session.qqUin = uin
        session.qqMusicKey = musicKey
        sessionStore.save(session)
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
            await qqSaveSession(
                nickname: nil,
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

    // MARK: - 网易：官方直连扫码

    /// v8：改走安卓同款 EAPI（interfacepc + EAPI 密文 + 桌面指纹），替代 v4–v7 的明文接口。
    /// 明文请求会被网易风控 -462/8821（v7 真机证实，关 VPN 也一样）；EAPI 本机实测已通
    /// （unikey 返 200、轮询返 801）。deviceId 与 Cookie 罐全程共用同一份（R3）。
    /// 流程：POST /eapi/login/qrcode/unikey 取 key → 本地生成二维码 → 轮询
    /// POST /eapi/login/qrcode/client/login（code：800 过期 / 801 等扫码 / 802 已扫待确认 / 803 成功）。
    /// v9：-462/8810/8821 不再 fail（安卓 NeteaseGateway.binding 原样返回 code，只在 803 时
    /// acceptLogin；风控只是“要求完成验证”，不是终局错误）。轮询继续跑满 150 次，用户在网易云
    /// 音乐里点确认并完成验证后会返 803；R4 诊断（首次出现时的轮询次数与是否到过 802）写进
    /// statusDetail。外层自动刷新（最多 6 张码）与单张码 150 次轮询保留。
    /// v11：主路用安卓同款 EAPI header（不含业务参数，见 V11-NOTES.md Step 2）；
    /// 若取 key 失败，兜底用旧 EAPI（header 含业务参数）再跑一次。跑满 6 张码仍未登上
    /// 时不再重复烧请求（网易限流到 2026-11-28 12:30 才能测，新路径记为未测试）。
    /// v23（工作流 F）：与安卓 v33 逐项 diff 定版——unikey type=3（整数）、
    /// 轮询 type="3"（字符串）、二维码内容、EAPI 加密、URL、UA/Referer、
    /// deviceId（UUID 小写持久化）、-462 等未知码继续轮询同 key——全部一致；
    /// 唯一字段级差异是安卓 transport 把会话 Cookie 并入 EAPI header JSON，
    /// 本版已补齐（见 NeteaseEAPI.params 的 cookies 参数）。
    /// v23（工作流 G）：新增网页端（WEAPI 直连 music.163.com）为新主路——
    /// 扫码 App 里提示的不再是 PC 端登录；PC/EAPI 降为兜底：网页端取 key
    /// 失败或轮询终局失败才回落。扫码页文案带路径名（neteasePathName 与
    /// statusDetail 的【网页端】/【PC 端】前缀），每轮 poll code 追加进
    /// statusDetail 的「码序」（F 的诊断要求），截图即可定版卡在哪一步。
    /// v24（V24-AUDIT B.3）：顺序对调回 PC/EAPI 主路、网页端兜底；
    /// 网页端按真实网页流补齐形状（unikey type=1 + noCheckToken、poll
    /// type=1、二维码内容带 chainId），删掉 v23 的 type=3 混血形状；
    /// 轮询改读全响应体：-462/8810 带 verifyUrl/redirectUrl 时把验证页
    /// 地址写进状态文案供用户打开，8821 是通道级终局裁决——显示服务端
    /// message 原文并停轮询，不再无限转圈误导用户去 App 里找验证页。
    /// v25（审计 B）：主路换中继代办 ncmbind（安卓 BindingRepository
    /// 同款，服务器以既有身份代办 unikey/校验）——iOS 自造的 PC 直连
    /// 与网页流两套指纹都被 8821 通道级裁决，只留作兜底（顺序：
    /// 中继 → PC/EAPI → 网页端）。全响应处理（8821 原文、-462 验证
    /// 页地址、803 收 cookie/profile）四路共用，未改。
    private func neteaseLoginFlow() async {
        // v24（V24-AUDIT B.3-1）：顺序对调——PC/EAPI 提回第一路先单独
        // 验证（v23 真机只跑到网页路就停了，EAPI 在 v23 构造下实际未被
        // 验证到，「EAPI 也卡」是 v22 旧结论）；网页端降为兜底。
        // v25（审计 B）：主路再换——走安卓日常能登的那条中继代办通道
        // ncmbind（BindingRepository 同款：POST ncmbind/qr/key 取 key、
        // GET ncmbind/qr/check 轮询；unikey 的铸造与校验由中继服务
        // 器以它自己的既有身份完成，App 不自铸身份）。iOS 自造的两
        // 套指纹（PC 直连 / 网页流）都被 8821 通道级裁决过，只保留
        // 为兜底：中继 → PC/EAPI（主 header → 旧 header 变体）→
        // 网页端。注意中继数据库故障期间 ncmbind 同样不可用（审计
        // B.3），取 key 失败会自动落到 EAPI，不会卡死在主路上。
        // v26（审计 §1/B）：v25 真机定版——中继路不是被网易拒，是被
        // 中继自己的账号门挡住：ncmbind 先验 CurrentMusic 服务器账号
        // 会话，iOS 裸调 qr/key 直接 401「未登录」，且失败原因被随后
        // 的静默回落覆盖。本版改法：① 流程先查服务器账号令牌，没
        // 令牌时在扫码页明示「需先登录服务器账号」并给登录入口，
        // 不再静默回落；② 有令牌时只跑中继主路（请求带 Bearer），
        // 未登成时停下亮出路径记录与手动次选，PC/网页只作扫码页上
        // 的手动按钮，不再自动串联回落。
        // v29（V29-AUDIT §1/§3.2）：**方向更正**——ncmbind 是安卓网关
        // 的本地路由名，安卓登录本就设备直连官方 EAPI（unikey +
        // client/login type=3），服务器只在登录之后收一份凭证同步
        // 备份、从不下发会话；v25/v26 把顺序读反了。本版改法：
        // ① 删除服务器令牌前置门（登录不再需要服务器账号）；
        // ② 自动主路改回直连 PC/EAPI（pcMain，取 key 失败时同属
        // PC 一路的 pcLegacyHeader 再试），且全程带着 v29 的持久
        // 热罐（§3.1）；③ 中继与网页端降为扫码页手动次选（中继
        // 仍需服务器令牌，只在用户手动点它且没令牌时才亮服务器
        // 账号入口，见 neteaseUseRelayPath）。
        neteaseAttempts = []
        let first = await neteaseLoginRun(kind: .pcMain, maxCodes: 3)
        let result: NeteaseRunResult
        switch first {
        case .loggedIn:
            return
        case .keyFetchFailed:
            if Task.isCancelled { return }
            result = await neteaseLoginRun(kind: .pcLegacyHeader, maxCodes: 3)
            if result == .loggedIn || Task.isCancelled { return }
        case .exhausted, .terminal:
            result = first
        }
        await MainActor.run {
            self.neteaseShowFallbackChoices = true
            // 终局裁决（8821）时状态文案已是服务端原文，不覆盖。
            if result != .terminal {
                self.state = .failed("直连登录未完成")
                self.statusDetail = "直连（PC 端）没能登上，原因见下方路径记录。可以点「重试」，或改用下面的中继 / 网页端手动再试。"
            }
        }
    }

    /// v29：扫码页手动次选——中继代办（ncmbind）。中继通道本身仍
    /// 先验服务器账号令牌：没令牌时只明示并亮出「登录服务器账号」
    /// 入口（neteaseNeedsServerLogin），不跑中继、不拦直连主路；
    /// 有令牌才经 startNeteaseManualPath 真跑。
    func neteaseUseRelayPath() {
        guard let token = sessionStore.serverBearerToken, !token.isEmpty else {
            Task { @MainActor in
                self.neteaseNeedsServerLogin = true
                self.statusDetail = "中继路需要先登录聚合音乐服务器账号。请点下方「登录服务器账号」，登完回来再点「改用中继登录」。直连主路不需要服务器账号，点「重试」即可。"
            }
            return
        }
        startNeteaseManualPath {
            await self.neteaseLoginRun(kind: .relay, maxCodes: 3)
        }
    }

    /// v26：扫码页手动次选——PC 端（主 header 一路；取 key 失败时
    /// 同属 PC 一路的旧 header 变体再试一次，与 v25 前的 PC 兜底同义）。
    func neteaseUsePCPath() {
        startNeteaseManualPath {
            let first = await self.neteaseLoginRun(kind: .pcMain, maxCodes: 3)
            switch first {
            case .loggedIn, .exhausted, .terminal:
                return first
            case .keyFetchFailed:
                return await self.neteaseLoginRun(kind: .pcLegacyHeader, maxCodes: 3)
            }
        }
    }

    /// v26：扫码页手动次选——网页端。
    func neteaseUseWebPath() {
        startNeteaseManualPath {
            await self.neteaseLoginRun(kind: .web, maxCodes: 3)
        }
    }

    /// 手动次选的任务骨架（与 startLogin 同款：先等旧任务完全停下）。
    /// 跑完未登成时重新亮出手动次选，状态文案指向路径记录。
    private func startNeteaseManualPath(
        _ run: @escaping () async -> NeteaseRunResult
    ) {
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        Task { @MainActor in
            self.neteaseShowFallbackChoices = false
            self.neteaseNeedsServerLogin = false
            self.state = .loadingKey
            self.statusDetail = "正在生成二维码…"
        }
        pollTask = Task {
            await previous?.value
            if Task.isCancelled { return }
            let result = await run()
            if result == .loggedIn || Task.isCancelled { return }
            await MainActor.run {
                self.neteaseShowFallbackChoices = true
                if result != .terminal {
                    self.statusDetail = "这条路也没能登上，原因见下方路径记录。可以换另一条路，或点「重试」从直连再来。"
                }
            }
        }
    }

    private enum NeteaseRunResult {
        case loggedIn
        case keyFetchFailed
        case exhausted
        /// v24：服务端终局裁决（如 8821），message 已原样显示，停轮询。
        case terminal
    }

    /// 登录路径种类：中继代办（ncmbind，v25 主路）/ 网页端（WEAPI）/
    /// PC 端安卓 header / PC 端旧 header 变体。
    private enum NeteasePathKind {
        case relay
        case web
        case pcMain
        case pcLegacyHeader

        var label: String {
            switch self {
            case .relay: return "中继"
            case .web: return "网页端"
            case .pcMain, .pcLegacyHeader: return "PC 端"
            }
        }
    }

    /// 按当前路径构造一条网易登录请求（unikey / client/login 共用）。
    private func neteaseLoginRequest(
        kind: NeteasePathKind, apiPath: String,
        payload: [String: Any], legacyBusiness: [String: String],
        deviceId: String
    ) -> URLRequest? {
        switch kind {
        case .relay:
            // 中继路不走 apiPath/payload 形状（取 key 是无参 POST、
            // 轮询是带 key 的 GET），在 neteaseLoginRun 里单独构造，
            // 不经本方法；这里返回 nil 只是防御。
            return nil
        case .web:
            return neteaseWEAPIRequest(apiPath: apiPath, payload: payload)
        case .pcMain:
            return neteaseEAPIRequest(
                apiPath: apiPath, payload: payload,
                headerBusiness: [:], deviceId: deviceId
            )
        case .pcLegacyHeader:
            return neteaseEAPIRequest(
                apiPath: apiPath, payload: payload,
                headerBusiness: legacyBusiness, deviceId: deviceId
            )
        }
    }

    /// 状态文案统一格式：【路径名】正文（码序：最近 10 个 poll code）。
    private func neteaseStatusText(
        kind: NeteasePathKind, _ base: String, codes: [Int]
    ) -> String {
        var text = "【\(kind.label)】\(base)"
        if !codes.isEmpty {
            text += "（码序：" + codes.suffix(10).map(String.init).joined(separator: " ") + "）"
        }
        return text
    }

    /// v26（审计 B2）：往「路径记录」追加一条并刷新上屏文案。
    /// 只由登录流程任务顺序调用（条目数组不跨线程并发写）；换路不
    /// 覆盖，下次截图一眼看全每条路的死因。
    private func recordNeteaseAttempt(_ entry: String) async {
        neteaseAttempts.append(entry)
        let text = "路径记录：" + neteaseAttempts.joined(separator: " → ")
        await MainActor.run { self.neteasePathAttempts = text }
    }

    /// 服务端错误原文摘要：error/message/msg 任一（顶层或 data 内），
    /// 截断 60 字；不是 JSON 时取正文前 60 字。只供路径记录上屏，
    /// 不落盘、不进日志文件。
    static func serverMessageSummary(data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for container in [json, (json["data"] as? [String: Any]) ?? [:]] {
                for key in ["error", "message", "msg"] {
                    if let value = container[key] as? String, !value.isEmpty {
                        return String(value.prefix(60))
                    }
                }
            }
            return ""
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        return String(text.prefix(60))
    }

    /// v25（审计 B）：中继 ncmbind 通道地址——与 MusicSourceAPI 的
    /// SourceConfiguration.neteaseRelayBaseURL 同一台中继
    /// （cm.bileizhen.top/cm），路径在其下拼 ncmbind/...。
    private func neteaseRelayURL(
        _ path: String, query: [String: String] = [:]
    ) -> URL? {
        var components = URLComponents(
            string: "https://cm.bileizhen.top/cm/" + path
        )
        if !query.isEmpty {
            components?.queryItems = query.map {
                URLQueryItem(name: $0.key, value: $0.value)
            }
        }
        return components?.url
    }

    private func neteaseLoginRun(
        kind: NeteasePathKind, maxCodes: Int
    ) async -> NeteaseRunResult {
        let deviceId = NeteaseDeviceID.current()
        await MainActor.run { self.neteasePathName = kind.label }
        var runResult: NeteaseRunResult = .exhausted
        codeLoop: for _ in 0..<maxCodes {
            if Task.isCancelled { return .exhausted }
            // 1. 取 key。
            // v24：unikey 形状按路径分开——PC/EAPI 是 type=3（安卓同款）；
            // 网页端按真实网页流是 type=1 且带 noCheckToken（v23 网页路
            // 塞 PC 的 type=3 是混血形状，审计 B.2-1/B.3-2 已定版删除）。
            let unikeyPayload: [String: Any] = kind == .web
                ? ["type": 1, "noCheckToken": true]
                : ["type": 3]
            let key: String
            do {
                if kind == .relay {
                    // v25（审计 B）：中继代办取 key——安卓
                    // BindingRepository.qrKey 同款：POST
                    // ncmbind/qr/key（无参），响应顶层 key 字段即
                    // unikey；二维码内容仍是官方 login?codekey=
                    // （qrUrl 同款，在下方共用构造）。
                    // v26（审计 §1）：请求带服务器账号 Bearer 令牌
                    // （安卓 AuthInterceptor 同款）——v29 起中继只是
                    // 手动次选，没令牌时 neteaseUseRelayPath 已明示
                    // 拦下、进不到这里；这里仍按「有才带」防御。
                    // 失败时 HTTP 状态与
                    // 服务端原文摘要记进路径记录（审计 B2），不再
                    // 只留一句泛化文案被下一路覆盖。
                    guard let keyURL = neteaseRelayURL("ncmbind/qr/key") else {
                        await recordNeteaseAttempt("中继 取key 地址构造失败")
                        fail("网易云服务不可用，请重试")
                        return .keyFetchFailed
                    }
                    var keyRequest = URLRequest(url: keyURL)
                    keyRequest.httpMethod = "POST"
                    keyRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    if let token = sessionStore.serverBearerToken, !token.isEmpty {
                        keyRequest.setValue(
                            "Bearer \(token)", forHTTPHeaderField: "Authorization"
                        )
                    }
                    let (data, response) = try await urlSession.data(for: keyRequest)
                    let http = response as? HTTPURLResponse
                    let status = http?.statusCode ?? 0
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    guard (200..<300).contains(status), let json else {
                        let summary = Self.serverMessageSummary(data: data)
                        await recordNeteaseAttempt(
                            "中继 取key HTTP \(status)"
                            + (summary.isEmpty ? "" : " \(summary)")
                        )
                        fail("网易云服务不可用，请重试")
                        return .keyFetchFailed
                    }
                    let value = (json["key"] as? String)
                        ?? (json["unikey"] as? String)
                        ?? ((json["data"] as? [String: Any])?["key"] as? String)
                        ?? ((json["data"] as? [String: Any])?["unikey"] as? String)
                    guard let value, !value.isEmpty else {
                        await recordNeteaseAttempt("中继 取key HTTP \(status) 响应无 key 字段")
                        fail("网易云服务不可用，请重试")
                        return .keyFetchFailed
                    }
                    if let http { captureCookies(from: http) }
                    key = value
                } else {
                    guard let keyRequest = neteaseLoginRequest(
                        kind: kind,
                        apiPath: "/api/login/qrcode/unikey",
                        payload: unikeyPayload,
                        legacyBusiness: ["type": "3"],
                        deviceId: deviceId
                    ) else {
                        await recordNeteaseAttempt("\(kind.label) 取key 请求构造失败")
                        fail("网易云服务不可用，请重试")
                        return .keyFetchFailed
                    }
                    let (data, response) = try await urlSession.data(for: keyRequest)
                    let http = response as? HTTPURLResponse
                    let status = http?.statusCode ?? 0
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    guard (200..<300).contains(status), let json,
                          (json["code"] as? Int) == 200 else {
                        // v26（审计 B2）：HTTP 状态 + 业务 code +
                        // 服务端原文摘要记进路径记录。
                        let summary = Self.serverMessageSummary(data: data)
                        let codeNote = (json?["code"] as? Int).map { " code=\($0)" } ?? ""
                        await recordNeteaseAttempt(
                            "\(kind.label) 取key HTTP \(status)\(codeNote)"
                            + (summary.isEmpty ? "" : " \(summary)")
                        )
                        fail("网易云服务不可用，请重试")
                        return .keyFetchFailed
                    }
                    // 安卓 gateway 同款：unikey 先取顶层，没有再看嵌套 data 对象
                    // （网页端 WEAPI 的 unikey 响应正是 {code:200, data:{unikey}}）。
                    let value = (json["unikey"] as? String)
                        ?? ((json["data"] as? [String: Any])?["unikey"] as? String)
                    guard let value, !value.isEmpty else {
                        await recordNeteaseAttempt("\(kind.label) 取key HTTP \(status) 响应无 unikey")
                        fail("网易云服务不可用，请重试")
                        return .keyFetchFailed
                    }
                    if let http { captureCookies(from: http) }
                    key = value
                    // v29（审计 §3.4）：取码时罐温取证——只记 cookie
                    // 名、绝不记值。失败截图据此一眼判定开扫码页时
                    // 罐子是热是冷（停损规则的判定依据）。
                    let jarNames = NeteaseCookieJar.names()
                    await recordNeteaseAttempt(
                        "取码时罐内 cookie：\(jarNames.count) 枚"
                        + (jarNames.isEmpty
                            ? "（冷罐）"
                            : "（\(jarNames.joined(separator: ", "))）")
                    )
                }
            } catch {
                await recordNeteaseAttempt("\(kind.label) 取key 网络异常")
                fail("网络异常，请重试")
                return .keyFetchFailed
            }
            // 2. 本地生成二维码。PC 路内容与安卓侧一致；v24：网页路按
            // 真实网页流在内容后带客户端生成的 chainId（审计 B.2-3 的
            // 形状缺项），每张码现生成一个。
            let qrContent = kind == .web
                ? "https://music.163.com/login?codekey=\(key)&chainId=\(UUID().uuidString)"
                : "https://music.163.com/login?codekey=\(key)"
            guard let qrImage = Self.makeQRCode(from: qrContent) else {
                await recordNeteaseAttempt("\(kind.label) 二维码生成失败")
                fail("二维码生成失败，请重试")
                return .exhausted
            }
            await MainActor.run {
                self.state = .waitingForScan(image: qrImage, key: key)
                self.statusDetail = self.neteaseStatusText(
                    kind: kind, "等待扫码（轮询中）…", codes: []
                )
            }

            // 3. 轮询 client/login（单张码最多 150 次 ≈ 5 分钟，给相册交接留足时间）。
            // v23（F 诊断）：每轮 code 追加进 pollCodes 并写进状态文案的
            // 「码序」，用户截图即可看到卡在哪个码、序列如何变化。
            var sawScanned = false
            var riskControlNote: String? = nil
            var pollCodes: [Int] = []
            pollLoop: for pollIndex in 0..<150 {
                if Task.isCancelled { return .exhausted }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return .exhausted }
                do {
                    // v24：poll 的 type 同样按路径分开——PC/EAPI 是
                    // 字符串 "3"（安卓同款），网页流是整数 1。
                    // v25：中继路轮询是 GET ncmbind/qr/check?key=
                    // （安卓 qrStatus 同款），响应同为 {code: 80x...}
                    // 形状，下方共用同一套读全响应处理（803 收
                    // cookie/profile、8821 原文、-462 验证页地址）。
                    let pollRequest: URLRequest?
                    if kind == .relay {
                        if let checkURL = neteaseRelayURL(
                            "ncmbind/qr/check", query: ["key": key]
                        ) {
                            var relayRequest = URLRequest(url: checkURL)
                            relayRequest.httpMethod = "GET"
                            relayRequest.setValue(
                                "identity", forHTTPHeaderField: "Accept-Encoding"
                            )
                            // v26（审计 §1.2）：轮询同样带 Bearer
                            // （安卓 AuthInterceptor 对 ncmbind 全部
                            // 请求统一加头，不只取 key 那一发）。
                            if let token = sessionStore.serverBearerToken,
                               !token.isEmpty {
                                relayRequest.setValue(
                                    "Bearer \(token)",
                                    forHTTPHeaderField: "Authorization"
                                )
                            }
                            pollRequest = relayRequest
                        } else {
                            pollRequest = nil
                        }
                    } else {
                        let pollPayload: [String: Any] = kind == .web
                            ? ["key": key, "type": 1]
                            : ["key": key, "type": "3"]
                        pollRequest = neteaseLoginRequest(
                            kind: kind,
                            apiPath: "/api/login/qrcode/client/login",
                            payload: pollPayload,
                            legacyBusiness: ["key": key, "type": "3"],
                            deviceId: deviceId
                        )
                    }
                    guard let pollRequest else {
                        continue
                    }
                    let (data, response) = try await urlSession.data(for: pollRequest)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode) else {
                        continue
                    }
                    // 成功时响应可能带 Set-Cookie（会话凭证），先收下来。
                    // v29（审计 §3.4）：直连路把本轮新入罐的 cookie 名
                    // 记进路径记录（只记名不记值），与取码时的罐温一行
                    // 合起来，截图即可判定罐子全程的冷热变化。
                    let jarNamesBefore = kind == .relay
                        ? [String]() : NeteaseCookieJar.names()
                    captureCookies(from: http)
                    if kind != .relay {
                        let newNames = NeteaseCookieJar.names()
                            .filter { !jarNamesBefore.contains($0) }
                        if !newNames.isEmpty {
                            await recordNeteaseAttempt(
                                "轮询#\(pollIndex + 1) 新增 cookie："
                                + newNames.joined(separator: ", ")
                            )
                        }
                    }
                    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let code = json["code"] as? Int else {
                        continue
                    }
                    pollCodes.append(code)
                    switch code {
                    case 803:
                        // 803 的响应体里也可能直接带 cookie 串（MUSIC_U=…），
                        // 一并收进网易持久罐（v29：不再写 QQ 罐）。
                        if let cookieString = json["cookie"] as? String {
                            var harvested: [String: String] = [:]
                            for pair in cookieString.components(separatedBy: ";") {
                                let kv = pair.components(separatedBy: "=")
                                if kv.count >= 2 {
                                    harvested[kv[0].trimmingCharacters(in: .whitespaces)] =
                                        kv[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
                                }
                            }
                            NeteaseCookieJar.merge(harvested)
                        }
                        let profile = json["profile"] as? [String: Any]
                        var uid = (profile?["userId"] as? Int).map(String.init)
                            ?? (profile?["uid"] as? Int).map(String.init)
                            ?? (profile?["userId"] as? String)
                            ?? (profile?["uid"] as? String)
                        var nickname = profile?["nickname"] as? String
                        // v29（审计 §1.3/G2）：803 只给 cookie 不给
                        // profile 时，安卓 acceptLogin 以 WEB 编码带刚
                        // 收的 cookie 补调 /api/w/nuser/account/get 再
                        // 落盘——此前 iOS 直接 uid=nil 落盘（能登但
                        // accountID 退化成 "netease"、昵称缺失）。
                        if uid == nil {
                            if let fetched = await neteaseFetchAccountProfile() {
                                uid = fetched.uid
                                if nickname == nil { nickname = fetched.nickname }
                            }
                        }
                        await MainActor.run {
                            self.statusDetail = self.neteaseStatusText(
                                kind: kind, "已确认，正在保存会话…", codes: pollCodes
                            )
                        }
                        await neteaseFinishLogin(uid: uid, nickname: nickname)
                        let succeeded = await MainActor.run { self.state == .success }
                        if succeeded {
                            await recordNeteaseAttempt("\(kind.label) 登录成功")
                            return .loggedIn
                        }
                        return .exhausted
                    case 802:
                        sawScanned = true
                        await MainActor.run {
                            self.state = .scanned
                            self.statusDetail = self.neteaseStatusText(
                                kind: kind, "已扫码，等待在手机上点确认…", codes: pollCodes
                            )
                        }
                        continue
                    case 801:
                        await MainActor.run {
                            self.statusDetail = self.neteaseStatusText(
                                kind: kind, "等待扫码（轮询中）…", codes: pollCodes
                            )
                        }
                        continue
                    case 800:
                        // 二维码过期：跳出内层，外层自动取新码继续。
                        break pollLoop
                    case -462, 8810:
                        // v24（审计 B.0/B.3-3）：轮询改读全响应体。-462 的
                        // 「验证」是一个网页（响应体 verifyUrl 指向
                        // st.music.163.com 验证页），网易 App 里根本没有
                        // 这一步——v9–v23 只读 code 就把整段响应丢了，
                        // 然后无限提示用户去完成一个不存在的步骤。现把
                        // 验证页地址写进状态文案供用户打开（message 有则
                        // 一并带上）；完成验证后轮询仍可能返 803，继续轮询。
                        if riskControlNote == nil {
                            riskControlNote = "（第 \(pollIndex + 1) 次轮询，\(sawScanned ? "已扫码待确认" : "未扫码")）"
                        }
                        let serverMessage = (json["message"] as? String) ?? ""
                        let verifyURL = (json["verifyUrl"] as? String)
                            ?? (json["redirectUrl"] as? String)
                            ?? ((json["data"] as? [String: Any])?["verifyUrl"] as? String)
                            ?? ""
                        var verifyBase = "网易要求完成验证"
                        if !serverMessage.isEmpty {
                            verifyBase += "：\(serverMessage)"
                        }
                        if !verifyURL.isEmpty {
                            verifyBase += "。请打开验证页完成验证，完成后回到这里等登录成功：\(verifyURL)"
                        } else {
                            verifyBase += "，请在网易云音乐里点确认并完成验证"
                        }
                        verifyBase += riskControlNote ?? ""
                        await MainActor.run {
                            if sawScanned { self.state = .scanned }
                            self.statusDetail = self.neteaseStatusText(
                                kind: kind, verifyBase, codes: pollCodes
                            )
                        }
                        continue
                    case 8821:
                        // v24（审计 B.0/B.3-3）：8821 是服务端对这条登录
                        // 通道/客户端身份的终局裁决（实测原文「请切换其他
                        // 登录方式或升级新版本再试」），不存在 App 内验证
                        // 步骤。把 message 原文显示出来并停轮询（置
                        // .terminal，外层据此换路径或收尾），不再无限转圈。
                        let serverMessage = (json["message"] as? String)
                            ?? "服务端拒绝了此登录方式（8821），请换一条路径再试"
                        await MainActor.run {
                            self.statusDetail = self.neteaseStatusText(
                                kind: kind, serverMessage, codes: pollCodes
                            )
                            self.state = .failed(serverMessage)
                        }
                        // v26（审计 B2）：终局裁决也进路径记录
                        // （原文截断 60 字），换路后仍看得见。
                        await recordNeteaseAttempt(
                            "\(kind.label) 轮询 8821 \(String(serverMessage.prefix(60)))"
                        )
                        runResult = .terminal
                        break codeLoop
                    default:
                        // 安卓同款：未知码不终局，保持同 key 继续轮询。
                        await MainActor.run {
                            self.statusDetail = self.neteaseStatusText(
                                kind: kind, "等待确认（服务端返回 \(code)，继续轮询）…",
                                codes: pollCodes
                            )
                        }
                        continue
                    }
                } catch {
                    continue
                }
            }
            if Task.isCancelled { return .exhausted }
            // 轮询结束（过期或 150 次走完）：外层自动取新码继续。
        }
        // v24：终局裁决（8821）已把服务端原文写进状态文案并置 .failed，
        // 这里不再覆盖成「二维码已过期」。
        if runResult != .terminal {
            // v26（审计 B2）：轮询耗尽（多张码都没扫成）也记一条。
            await recordNeteaseAttempt("\(kind.label) 轮询结束未登录")
            await MainActor.run { self.state = .expired }
        }
        return runResult
    }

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
    }

    /// v33：官网页登录的收割入口（NeteaseWebLoginView 调用）。网页里
    /// 登录成功后，WKWebView 的 cookie 存储里会出现 MUSIC_U——把整批
    /// 163.com cookie 并入 v29 持久罐，再走既有 account/get 校验
    /// （neteaseFetchAccountProfile，WEAPI /api/w/nuser/account/get），
    /// 拿到 profile 就复用 neteaseFinishLogin 落盘，与 QR-803 成功
    /// 完全同一套状态（首页收藏/歌单/播放随之解锁）。App 只收 cookie
    /// 结果，网页里输入的账号密码验证码一概不经手。成败都记一条
    /// 路径记录（只记 MUSIC_U 有/无与校验结果，绝不记值）。
    func neteaseAcceptWebLoginCookies(_ harvested: [String: String]) {
        NeteaseCookieJar.merge(harvested)
        guard let musicU = harvested["MUSIC_U"], !musicU.isEmpty else {
            Task { await self.recordNeteaseAttempt("官网页登录 凭证已收割 MUSIC_U 无 → 未完成登录") }
            return
        }
        // 已提交到这条路：停掉扫码轮询，免得它随后把状态覆盖掉。
        let previous = pollTask
        pollTask = nil
        previous?.cancel()
        pollTask = Task {
            await previous?.value
            if Task.isCancelled { return }
            let fetched = await self.neteaseFetchAccountProfile()
            if let fetched, let uid = fetched.uid, !uid.isEmpty {
                await self.recordNeteaseAttempt("官网页登录 凭证已收割 MUSIC_U 有 → account/get 成功")
                await self.neteaseFinishLogin(uid: uid, nickname: fetched.nickname)
            } else {
                await self.recordNeteaseAttempt("官网页登录 凭证已收割 MUSIC_U 有 → account/get 失败")
                await MainActor.run {
                    self.state = .failed("官网登录凭证校验未通过")
                    self.statusDetail = "网页里已经登录，但账号校验没过（account/get 没返回账号资料），原因见下方路径记录。可以点「重试」，或换下面的其他路再试。"
                    self.neteaseShowFallbackChoices = true
                }
            }
        }
    }


    // MARK: - 汽水：抖音 OAuth 扫码（v28）

    /// 汽水登录（安卓 QishuiRepository.qr/poll 原样，见 QishuiClient）：
    /// get_qrcode 取码 → check_qrcode 轮询 → confirmed 后在 client 内
    /// 完成换票全链（access/code/get → guard CSR → get_access_ticket →
    /// /me/info/），成功才由这里把 session 存进 SessionStore（保险箱只在
    /// 登录成功那一刻写，与 QQ/网易同规矩）。码过期自动换一张，最多 6 张。
    /// guard 自检结论先写进 qishuiDiagnostic——自检不过大概率登录也会挂，
    /// 要在扫码页直接看得见。
    private func qishuiLoginFlow() async {
        let client = QishuiClient.shared
        let checkResult = client.runGuardSelfCheckIfNeeded()
        await MainActor.run {
            self.qishuiDiagnostic = checkResult
            if client.ticketExpired {
                self.qishuiDiagnostic += "\n上次登录已过期，本次为重新扫码"
            }
        }
        for _ in 0..<6 {
            if Task.isCancelled { return }
            let payload: QishuiClient.QRPayload
            do {
                payload = try await client.fetchQRCode()
            } catch {
                if Task.isCancelled { return }
                fail(error.localizedDescription)
                return
            }
            guard let image = UIImage(data: payload.imageData) else {
                fail("汽水音乐二维码生成失败")
                return
            }
            await MainActor.run {
                self.state = .waitingForScan(image: image, key: payload.token)
                self.statusDetail = "用抖音 App 扫码登录（等待扫码，过期自动换一张）…"
            }
            // 单张码轮询：每 2 秒一次，上限 150 次（约 5 分钟，与 QQ 同量级）。
            var expired = false
            for _ in 0..<150 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                do {
                    switch try await client.pollQRCode(token: payload.token) {
                    case .confirmed(let session):
                        sessionStore.save(session)
                        await MainActor.run { self.state = .success }
                        return
                    case .waiting(let status):
                        switch status {
                        case "scanned":
                            await MainActor.run {
                                self.state = .scanned
                                self.statusDetail = "已扫码，等待在抖音里点确认授权…"
                            }
                        case "expired":
                            expired = true
                        case "refused":
                            fail("已在抖音里拒绝授权，请重新扫码")
                            return
                        default:
                            break
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                    fail(error.localizedDescription)
                    return
                }
                if expired { break }
            }
            // 码过期：换下一张（外层 for 继续）。
        }
        if Task.isCancelled { return }
        await MainActor.run { self.state = .expired }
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


// MARK: - 聚合音乐服务器账号（v26，审计 §1）

/// 服务器账号登录结果（与安卓 AuthRepository.loginOutcome 同构）：
/// 直接拿到令牌 / 需要二次验证 / 失败（带可读原因）。
enum ServerLoginOutcome {
    case signedIn
    case challenge
    case failure(String)
}

/// CurrentMusic 服务器账号登录服务。基址与中继同台
/// （https://cm.bileizhen.top/cm/），端点按安卓 AuthRepository
/// smali 逐项核实：POST auth/login {username, password, device,
/// platform:"app"}、POST auth/login/email/code {email} 发码、
/// POST auth/login/email {email, code, device, platform:"app"}、
/// 挑战完成 POST auth/2fa/login {challengeToken, code} 或
/// auth/security-question/login {challengeToken, answer}。响应
/// loginOutcome 同款分流：requires2FA / requiresSecurityQuestion
/// 恰一 + challengeToken → 挑战；否则 LoginDto {token, user}。
/// 密码/验证码只在请求那一刻用，不落盘、不进任何日志与诊断；
/// 令牌成功后经 SessionStore 存 Keychain（诊断只许报长度，本
/// 服务连长度都不报）。
@MainActor
final class ServerAccountService: ObservableObject {
    @Published private(set) var isBusy = false
    @Published private(set) var statusMessage: String?
    /// 待完成的二次验证（登录响应下发 challengeToken 时置位）。
    @Published private(set) var pendingChallenge: PendingChallenge?

    struct PendingChallenge: Equatable {
        var isTwoFactor: Bool
        var token: String
        var question: String?
    }

    static let baseURLString = "https://cm.bileizhen.top/cm/"

    private let sessionStore: SessionStore
    private let urlSession: URLSession
    /// 本轮登录用的登录名（挑战完成后落盘 accountID 用）。
    private var pendingAccountID = ""

    init(sessionStore: SessionStore = .shared, urlSession: URLSession = .shared) {
        self.sessionStore = sessionStore
        self.urlSession = urlSession
    }

    private static var deviceName: String { UIDevice.current.model }

    /// 发送邮箱登录验证码（POST auth/login/email/code）。
    func sendEmailCode(email: String) async {
        let trimmed = email.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            statusMessage = "请先填写邮箱"
            return
        }
        isBusy = true
        defer { isBusy = false }
        switch await post(path: "auth/login/email/code", body: ["email": trimmed]) {
        case .http(let status, _) where (200..<300).contains(status):
            statusMessage = "验证码已发送，请查收邮箱，填入验证码后点登录"
        case .http(let status, let json):
            statusMessage = "发送失败（HTTP \(status)）："
                + (Self.errorText(from: json) ?? "请稍后重试")
        case .network(let message):
            statusMessage = "发送失败：\(message)"
        }
    }

    /// 账号+密码登录（POST auth/login）。
    func login(username: String, password: String) async -> ServerLoginOutcome {
        let name = username.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !password.isEmpty else {
            return .failure("请填写用户名和密码")
        }
        isBusy = true
        defer { isBusy = false }
        pendingChallenge = nil
        let result = await post(path: "auth/login", body: [
            "username": name, "password": password,
            "device": Self.deviceName, "platform": "app",
        ])
        switch result {
        case .http(let status, let json):
            return applyLoginResponse(json: json, httpStatus: status, accountID: name)
        case .network(let message):
            return .failure("网络异常：\(message)")
        }
    }

    /// 邮箱+验证码登录（POST auth/login/email）。
    func loginWithEmail(email: String, code: String) async -> ServerLoginOutcome {
        let mail = email.trimmingCharacters(in: .whitespaces)
        let trimmedCode = code.trimmingCharacters(in: .whitespaces)
        guard !mail.isEmpty, !trimmedCode.isEmpty else {
            return .failure("请填写邮箱和验证码")
        }
        isBusy = true
        defer { isBusy = false }
        pendingChallenge = nil
        let result = await post(path: "auth/login/email", body: [
            "email": mail, "code": trimmedCode,
            "device": Self.deviceName, "platform": "app",
        ])
        switch result {
        case .http(let status, let json):
            return applyLoginResponse(json: json, httpStatus: status, accountID: mail)
        case .network(let message):
            return .failure("网络异常：\(message)")
        }
    }

    /// 完成二次验证：2FA 走 auth/2fa/login {challengeToken, code}，
    /// 安全问题走 auth/security-question/login {challengeToken,
    /// answer}；响应同走 loginOutcome 分流。
    func verifyChallenge(input: String) async -> ServerLoginOutcome {
        guard let challenge = pendingChallenge else {
            return .failure("没有待完成的验证，请重新登录")
        }
        let value = input.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else {
            return .failure(challenge.isTwoFactor ? "请填写两步验证码" : "请填写安全问题答案")
        }
        isBusy = true
        defer { isBusy = false }
        var body: [String: Any] = ["challengeToken": challenge.token]
        if challenge.isTwoFactor { body["code"] = value } else { body["answer"] = value }
        let result = await post(
            path: challenge.isTwoFactor ? "auth/2fa/login" : "auth/security-question/login",
            body: body
        )
        switch result {
        case .http(let status, let json):
            return applyLoginResponse(
                json: json, httpStatus: status, accountID: pendingAccountID
            )
        case .network(let message):
            return .failure("网络异常：\(message)")
        }
    }

    // MARK: - 内部

    private enum PostResult {
        case http(status: Int, json: [String: Any]?)
        case network(String)
    }

    private func post(path: String, body: [String: Any]) async -> PostResult {
        guard let url = URL(string: Self.baseURLString + path),
              let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            return .network("请求构造失败")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = httpBody
        do {
            let (data, response) = try await urlSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return .http(status: status, json: json)
        } catch {
            return .network(error.localizedDescription)
        }
    }

    /// 安卓 loginOutcome 同款分流 + acceptLogin 落盘：挑战标志
    /// 任一为真时记下 challengeToken 进二次验证；否则解
    /// LoginDto {token, user} 并把令牌存进 Keychain。
    private func applyLoginResponse(
        json: [String: Any]?, httpStatus: Int, accountID: String
    ) -> ServerLoginOutcome {
        let body = (json?["data"] as? [String: Any]) ?? json
        guard let body else {
            return .failure("服务器无响应（HTTP \(httpStatus)）")
        }
        guard (200..<300).contains(httpStatus) else {
            return .failure(
                "登录失败（HTTP \(httpStatus)）："
                + (Self.errorText(from: json) ?? "请检查账号信息后重试")
            )
        }
        let requires2FA = (body["requires2FA"] as? Bool) ?? false
        let requiresQuestion = (body["requiresSecurityQuestion"] as? Bool) ?? false
        if requires2FA || requiresQuestion {
            let challengeToken = (body["challengeToken"] as? String) ?? ""
            guard !challengeToken.isEmpty else {
                return .failure("服务器要求二次验证，但未下发 challengeToken，请稍后重试")
            }
            pendingChallenge = PendingChallenge(
                isTwoFactor: requires2FA, token: challengeToken,
                question: body["securityQuestion"] as? String
            )
            pendingAccountID = accountID
            return .challenge
        }
        guard let token = body["token"] as? String, !token.isEmpty else {
            return .failure(
                "登录响应缺少令牌："
                + (Self.errorText(from: json) ?? "未知原因")
            )
        }
        let user = body["user"] as? [String: Any]
        let displayName = (user?["nickname"] as? String)
            ?? (user?["username"] as? String)
        sessionStore.saveServerAccount(ServerAccountSession(
            accountID: accountID, token: token,
            displayName: displayName, server: Self.baseURLString
        ))
        pendingChallenge = nil
        return .signedIn
    }

    /// 服务端错误原文（error/message/msg 任一，顶层或 data 内）。
    static func errorText(from json: [String: Any]?) -> String? {
        guard let json else { return nil }
        for container in [json, (json["data"] as? [String: Any]) ?? [:]] {
            for key in ["error", "message", "msg"] {
                if let value = container[key] as? String, !value.isEmpty {
                    return value
                }
            }
        }
        return nil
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
