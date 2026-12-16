import CommonCrypto
import CryptoKit
import Foundation

/// v147：酷狗概念版（lite 身份 appid 3116，独立 token
/// 槽与标准版不互通）。协议事实出处 MakcRe/KuGouMusicApi
/// （MIT）platform=lite，独立实现；music-lib（AGPL）只
/// 看事实未抄代码。短信登录/续期/每日 VIP/搜索/收藏/
/// 取址/歌词全路径；响应字段多形状兼容（上游透传，
/// 字段名待真机样本核对，探针记形状）。
enum KugouLiteError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

final class KugouLiteClient {
    static let shared = KugouLiteClient()
    private init() {}

    static let appID = 3116
    static let clientVer = "11440"
    static let androidSalt = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA"
    static let signKeySalt = "185672dd44712f60bb1736df5a377e82"
    static let gatewayBase = "https://gateway.kugou.com"
    static let androidUA =
        "Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi"
    static let loginUA = "Android16-1070-11440-130-0-LOGIN-wifi"
    private static let rsaModulusHex =
        "c40a2d0da76511f3bb1cc2bbd3afbd8bea83b4d6b05b6c13eb8920c53f1af7"
        + "679b32ba0d0edb843240ef1b836efed3ee240734c14c1399fd6594d16af22f"
        + "52525d14d72e0155c6dcc8638d4f7bb94f3a0b1f4c29f991972f2a160a25e"
        + "b0a9e724336be7f69bbd319ffab1c6dd8470b021dc434f3faba89f4a2a01b3"
        + "3bdbdd08b"

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var fingerprintCache: (value: String, at: Date)?
    /// v151：最近一次取址的候选源序（songID → 源序），
    /// 播放器层首候选失败时 PlaybackService 按序取
    /// 下一候选（backupUrl 等）同代次重试，不必重走
    /// verify/authz/tracker。只存内存、不落盘（地址
    /// 带签名有时效）。lock 护（救援并行取址会并发写）。
    private var playCandidateStash: [String: [AudioSource]] = [:]
    /// v154：换域变体定性拒缓存（换域 URL → 已拒，
    /// 只存内存、不落盘、不进探针）。同一首歌
    /// auth320 与 auth320-r 等重试程常回同一批
    /// 候选/同一路径，换域结论（404/TLS 等定性
    /// 拒）不会因换路由改变，重复预检只拖时长、
    /// 刷探针。只缓存定性拒：不确定（超时/5xx）
    /// 可能只是瞬时网络问题，不缓存、下一程可
    /// 再试。lock 护（与 stash 同锁，临界区无
    /// await）。签名 URL 有时效且键含完整签名，
    /// 跨歌/跨天不会误命中；超 128 条整表清。
    private var swapRejectCache: Set<String> = []

    /// v151：概念版 CDN 请求头——预检与 AVPlayer
    /// （AVURLAssetHTTPHeaderFieldsKey）共用同一套，
    /// 预检通过才对播放器有意义。此前播放器裸
    /// AVPlayerItem(url:) 无 UA/Referer，CDN 防盗链
    /// 403 时取址探针全绿、播放器静默失败（假设，
    /// 待真机 playerfail 探针定音）。
    static let playbackHeaders: [String: String] = [
        "User-Agent": androidUA,
        "Referer": "https://www.kugou.com/",
    ]

    /// 播放器层候选重试：取 after 之后的下一候选源。
    func nextPlayCandidate(
        songID: String, after url: URL
    ) -> AudioSource? {
        lock.lock()
        defer { lock.unlock() }
        guard let stash = playCandidateStash[songID],
              let index = stash.firstIndex(
                where: { $0.url == url }),
              index + 1 < stash.count else { return nil }
        return stash[index + 1]
    }

    private func storePlayCandidates(
        songID: String, _ sources: [AudioSource]
    ) {
        lock.lock()
        playCandidateStash[songID] = sources
        lock.unlock()
    }

    // MARK: - 探针 kgl-（落盘，默认隐藏，只记事件/码/首数）

    private(set) var lastAuthProbe: String {
        get { defaults.string(forKey: "juhe.kgl.probe.auth") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.kgl.probe.auth") }
    }
    private(set) var lastLikedProbe: String {
        get { defaults.string(forKey: "juhe.kgl.probe.liked") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.kgl.probe.liked") }
    }
    private(set) var lastLoginProbe: String {
        get { defaults.string(forKey: "juhe.kgl.probe.login") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.kgl.probe.login") }
    }

    private func stamp(_ prefix: String, _ event: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return "\(prefix) \(formatter.string(from: Date())) \(event)"
    }

    private func chain(_ current: String, _ segment: String) -> String {
        var merged = current.isEmpty
            ? segment : current + " → " + segment
        while merged.count > 480 {
            var segments = merged.components(separatedBy: " → ")
            guard segments.count > 1 else { break }
            segments.removeFirst()
            merged = segments.joined(separator: " → ")
        }
        return merged
    }

    func noteAuthProbe(_ event: String) {
        lastAuthProbe = chain(lastAuthProbe, stamp("kgl-auth", event))
    }
    func noteLikedProbe(_ event: String) {
        lastLikedProbe = stamp("kgl-liked", event)
    }
    func noteLoginProbe(_ event: String) {
        lastLoginProbe = chain(lastLoginProbe, stamp("kgl-login", event))
    }
    func noteSyncSlotProbe(_ event: String) {
        noteLikedProbe(event)
        noteAuthProbe(event)
    }

    private(set) var expiredFlag: Bool {
        get { defaults.bool(forKey: "juhe.kgl.expired") }
        set { defaults.set(newValue, forKey: "juhe.kgl.expired") }
    }
    func clearExpiredFlag() { expiredFlag = false }

    // MARK: - 工具

    static func md5Hex(_ string: String) -> String {
        Insecure.MD5.hash(data: Data(string.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        let chars = [Character](hex)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = 0
        while index < chars.count {
            guard let byte = UInt8(
                String(chars[index...index + 1]), radix: 16)
            else { return nil }
            bytes.append(byte)
            index += 2
        }
        return Data(bytes)
    }

    private static func aesCBC(
        _ data: Data, key: String, iv: String, encrypt: Bool
    ) -> Data? {
        let keyBytes = [UInt8](key.utf8)
        let ivBytes = [UInt8](iv.utf8)
        guard keyBytes.count == kCCKeySizeAES256
                || keyBytes.count == kCCKeySizeAES128,
              ivBytes.count == kCCBlockSizeAES128 else { return nil }
        var out = [UInt8](
            repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLength = 0
        let status = CCCrypt(
            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionPKCS7Padding),
            keyBytes, keyBytes.count, ivBytes,
            [UInt8](data), data.count,
            &out, out.count, &outLength)
        guard status == kCCSuccess else { return nil }
        return Data(out[..<outLength])
    }

    /// RSA 裸 modPow（lite 公钥 e=65537）：明文左对齐
    /// 右补零到 128 字节（pk 口径）；PKCS#1 块已满
    /// 128 字节时补零为空操作（register p 口径）。
    private static func rsaModPowHex(
        _ messageInput: [UInt8]
    ) -> String? {
        guard let modulusData = dataFromHex(rsaModulusHex)
        else { return nil }
        let modulus = [UInt8](modulusData)
        var message = messageInput
        guard message.count <= modulus.count else { return nil }
        message += [UInt8](
            repeating: 0, count: modulus.count - message.count)
        func normalized(_ value: [UInt8]) -> [UInt8] {
            var out = value
            while out.count > 1, out.first == 0 { out.removeFirst() }
            return out
        }
        func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
            let x = normalized(a)
            let y = normalized(b)
            if x.count != y.count { return x.count < y.count ? -1 : 1 }
            for index in x.indices where x[index] != y[index] {
                return x[index] < y[index] ? -1 : 1
            }
            return 0
        }
        func subtract(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: a.count)
            var borrow = 0
            for index in stride(from: a.count - 1, through: 0, by: -1) {
                let subtrahend = index >= a.count - b.count
                    ? Int(b[index - (a.count - b.count)]) : 0
                var value = Int(a[index]) - subtrahend - borrow
                if value < 0 { value += 256; borrow = 1 }
                else { borrow = 0 }
                out[index] = UInt8(value)
            }
            return normalized(out)
        }
        func add(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
            let count = max(a.count, b.count)
            var out = [UInt8](repeating: 0, count: count + 1)
            var carry = 0
            for offset in 0..<count {
                let av = offset < a.count
                    ? Int(a[a.count - 1 - offset]) : 0
                let bv = offset < b.count
                    ? Int(b[b.count - 1 - offset]) : 0
                let sum = av + bv + carry
                out[count - offset] = UInt8(sum % 256)
                carry = sum / 256
            }
            out[0] = UInt8(carry)
            return normalized(out)
        }
        func shiftLeftOne(_ a: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: a.count + 1)
            var carry: UInt8 = 0
            for index in stride(from: a.count - 1, through: 0, by: -1) {
                out[index + 1] = (a[index] << 1) | carry
                carry = a[index] >> 7
            }
            out[0] = carry
            return normalized(out)
        }
        func modMul(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
            var result: [UInt8] = [0]
            for byte in b {
                for bit in stride(from: 7, through: 0, by: -1) {
                    result = shiftLeftOne(result)
                    if compare(result, modulus) >= 0 {
                        result = subtract(result, modulus)
                    }
                    if (byte >> UInt8(bit)) & 1 == 1 {
                        result = add(result, a)
                        if compare(result, modulus) >= 0 {
                            result = subtract(result, modulus)
                        }
                    }
                }
            }
            return result
        }
        var result: [UInt8] = [1]
        let exponent = 65537
        for bit in stride(from: 16, through: 0, by: -1) {
            result = modMul(result, result)
            if (exponent >> bit) & 1 == 1 {
                result = modMul(result, message)
            }
        }
        let padded = [UInt8](
            repeating: 0, count: max(0, modulus.count - result.count))
            + result
        return hexString(Data(padded))
    }

    private static func rsaRawEncryptHex(
        _ plaintext: String
    ) -> String? {
        rsaModPowHex([UInt8](plaintext.utf8))
    }

    private static func rsaPkcs1EncryptHex(
        _ plaintext: String
    ) -> String? {
        let body = [UInt8](plaintext.utf8)
        guard body.count <= 128 - 11 else { return nil }
        var block: [UInt8] = [0x00, 0x02]
        while block.count < 128 - body.count - 1 {
            var byte: UInt8 = 0
            while byte == 0 { byte = UInt8.random(in: 0...255) }
            block.append(byte)
        }
        block.append(0x00)
        block += body
        return rsaModPowHex(block)
    }

    static func jsonEscape(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    static func jsonString(_ text: String) -> String {
        "\"\(jsonEscape(text))\""
    }

    static func jsonObject(_ pairs: [(String, String)]) -> String {
        "{" + pairs.map { "\(jsonString($0.0)):\($0.1)" }
            .joined(separator: ",") + "}"
    }

    static func str(_ dict: [String: Any]?, _ key: String) -> String {
        guard let value = dict?[key] else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            if number.doubleValue == Double(number.int64Value) {
                return String(number.int64Value)
            }
            return number.stringValue
        }
        return ""
    }

    static func num(_ dict: [String: Any]?, _ key: String) -> Int {
        if let number = dict?[key] as? NSNumber {
            return number.intValue
        }
        if let string = dict?[key] as? String {
            return Int(string) ?? 0
        }
        return 0
    }

    static func obj(
        _ dict: [String: Any]?, _ key: String
    ) -> [String: Any] {
        (dict?[key] as? [String: Any]) ?? [:]
    }

    static func arr(
        _ dict: [String: Any]?, _ key: String
    ) -> [[String: Any]] {
        (dict?[key] as? [[String: Any]]) ?? []
    }

    static func firstText(
        _ dict: [String: Any]?, _ keys: [String]
    ) -> String {
        for key in keys {
            let value = str(dict, key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    static func parseJSON(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]
    }

    private static func makeURL(
        _ base: String, query: [(String, String)]
    ) -> URL? {
        var components = URLComponents(string: base)
        components?.queryItems = query.map {
            URLQueryItem(name: $0.0, value: $0.1)
        }
        return components?.url
    }

    // MARK: - 设备身份 / 签名 / 传输

    private func deviceIdentity(
    ) async -> (dfid: String, mid: String, guid: String) {
        var guid = defaults.string(forKey: "juhe.kgl.guid") ?? ""
        if guid.isEmpty {
            guid = UUID().uuidString
            defaults.set(guid, forKey: "juhe.kgl.guid")
        }
        var mid = defaults.string(forKey: "juhe.kgl.mid") ?? ""
        if mid.isEmpty {
            mid = Self.md5Hex(UUID().uuidString)
            defaults.set(mid, forKey: "juhe.kgl.mid")
        }
        var dfid = defaults.string(forKey: "juhe.kgl.dfid") ?? ""
        if dfid.isEmpty || dfid == "-" {
            // 会话槽里存过真 dfid 就回收（同标准版口径），
            // 不因持久化丢失重注册。
            let sessionDfid = SessionStore.shared
                .session(for: .kugouLite)?.kugouDfid ?? ""
            if !sessionDfid.isEmpty, sessionDfid != "-" {
                dfid = sessionDfid
                defaults.set(dfid, forKey: "juhe.kgl.dfid")
            }
        }
        if dfid.isEmpty || dfid == "-" {
            // v150：register 失败退避 10 分钟。此前 dfid
            // 不落盘导致每次 gateway 请求前都先打一发
            // register_dev（收藏/搜索/取址全被拖慢且易
            // 触发风控）；退避期内 dfid="-" 继续。
            let failAt = defaults.double(
                forKey: "juhe.kgl.registerFailAt")
            if Date().timeIntervalSince1970 - failAt >= 600 {
                dfid = await registerDevice(
                    mid: mid, guid: guid) ?? "-"
                if dfid != "-" {
                    defaults.set(dfid, forKey: "juhe.kgl.dfid")
                    defaults.removeObject(
                        forKey: "juhe.kgl.registerFailAt")
                } else {
                    defaults.set(
                        Date().timeIntervalSince1970,
                        forKey: "juhe.kgl.registerFailAt")
                }
            } else {
                dfid = "-"
            }
        }
        return (dfid, mid, guid)
    }

    private static func signature(
        _ params: [String: String], body: String
    ) -> String {
        let paramsString = params.keys.sorted()
            .map { "\($0)=\(params[$0] ?? "")" }.joined()
        return md5Hex(androidSalt + paramsString + body + androidSalt)
    }

    private static func defaultParams(
        dfid: String, mid: String, clientVer: String = clientVer,
        token: String = "", userid: String = ""
    ) -> [String: String] {
        var params: [String: String] = [
            "dfid": dfid, "mid": mid, "uuid": "-",
            "appid": String(appID), "clientver": clientVer,
            "clienttime": String(Int64(Date().timeIntervalSince1970)),
        ]
        if !token.isEmpty { params["token"] = token }
        if !userid.isEmpty, userid != "0" {
            params["userid"] = userid
        }
        return params
    }

    private static func headers(
        dfid: String, mid: String, userAgent: String,
        clienttime: String, router: String? = nil
    ) -> [String: String] {
        var headers: [String: String] = [
            "dfid": dfid, "mid": mid, "clienttime": clienttime,
            "kg-rc": "1", "kg-thash": "5d816a0", "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "User-Agent": userAgent,
        ]
        if let router { headers["x-router"] = router }
        return headers
    }

    /// v150：回原始 Data + HTTP 码，不因非 2xx 抛错；
    /// 取址/register 探针要靠 http 码定音（v148 只记
    /// fail，404 死在哪一步看不见）。网络层错误仍抛。
    private func rawRequestFull(
        method: String, url: URL, headers: [String: String],
        body: String?
    ) async throws -> (data: Data, http: Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = method
        if let body { request.httpBody = body.data(using: .utf8) }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            let http = (response as? HTTPURLResponse)?
                .statusCode ?? -1
            return (data, http)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw KugouLiteError.message(
                "酷狗概念版请求失败：\(error.localizedDescription)")
        }
    }

    private func rawRequest(
        method: String, url: URL, headers: [String: String],
        body: String?
    ) async throws -> Data {
        let (data, http) = try await rawRequestFull(
            method: method, url: url, headers: headers,
            body: body)
        guard (200..<300).contains(http) else {
            throw KugouLiteError.message(
                "酷狗概念版请求失败（HTTP \(http)）")
        }
        return data
    }

    /// 网关签名请求：query 默认参数+extra，body 入签。
    private func gateway(
        method: String, path: String, router: String?,
        extraQuery: [String: String] = [:], body: String?,
        session: MusicSession?, clientVer: String = clientVer,
        userAgent: String = androidUA,
        contentType: String? = "application/json"
    ) async throws -> [String: Any] {
        let identity = await deviceIdentity()
        let token = session?.kugouToken ?? ""
        let userid = session?.accountID ?? ""
        var query = Self.defaultParams(
            dfid: identity.dfid, mid: identity.mid,
            clientVer: clientVer, token: token, userid: userid)
        for (key, value) in extraQuery { query[key] = value }
        query["signature"] = Self.signature(query, body: body ?? "")
        guard let url = Self.makeURL(
            Self.gatewayBase + path,
            query: query.keys.sorted().map { ($0, query[$0] ?? "") })
        else { throw KugouLiteError.message("酷狗概念版地址无效") }
        var headers = Self.headers(
            dfid: identity.dfid, mid: identity.mid,
            userAgent: userAgent,
            clienttime: query["clienttime"] ?? "", router: router)
        if let contentType, body != nil {
            headers["Content-Type"] = contentType
        }
        let data = try await rawRequest(
            method: method, url: url, headers: headers, body: body)
        guard let json = Self.parseJSON(data) else {
            throw KugouLiteError.message(
                "酷狗概念版响应不可解析（len=\(data.count)）")
        }
        return json
    }

    private func registerDevice(
        mid: String, guid: String
    ) async -> String? {
        let session = SessionStore.shared.session(for: .kugouLite)
        let fingerprint = Self.jsonObject([
            ("availableRamSize", "4983533568"),
            ("availableRomSize", "48114719"),
            ("availableSDSize", "48114717"),
            ("basebandVer", Self.jsonString("")),
            ("batteryLevel", "100"),
            ("batteryStatus", "3"),
            ("brand", Self.jsonString("Redmi")),
            ("buildSerial", Self.jsonString("unknown")),
            ("device", Self.jsonString("marble")),
            ("imei", Self.jsonString(guid)),
            ("imsi", Self.jsonString("")),
            ("manufacturer", Self.jsonString("Xiaomi")),
            ("uuid", Self.jsonString(guid)),
            ("accelerometer", "false"),
            ("accelerometerValue", Self.jsonString("")),
            ("gravity", "false"),
            ("gravityValue", Self.jsonString("")),
            ("gyroscope", "false"),
            ("gyroscopeValue", Self.jsonString("")),
            ("light", "false"),
            ("lightValue", Self.jsonString("")),
            ("magnetic", "false"),
            ("magneticValue", Self.jsonString("")),
            ("orientation", "false"),
            ("orientationValue", Self.jsonString("")),
            ("pressure", "false"),
            ("pressureValue", Self.jsonString("")),
            ("step_counter", "false"),
            ("step_counterValue", Self.jsonString("")),
            ("temperature", "false"),
            ("temperatureValue", Self.jsonString("")),
        ])
        let aesKey = String(
            (0..<6).map { _ in
                "abcdefghijklmnopqrstuvwxyz0123456789"
                    .randomElement() ?? "a"
            })
        let keyDigest = Self.md5Hex(aesKey)
        let encryptKey = String(keyDigest.prefix(16))
        let encryptIV = String(keyDigest.suffix(16))
        guard let cipher = Self.aesCBC(
                Data(fingerprint.utf8),
                key: encryptKey, iv: encryptIV, encrypt: true),
              let p = Self.rsaPkcs1EncryptHex(Self.jsonObject([
                  ("aes", Self.jsonString(aesKey)),
                  ("uid", String(Int64(session?.accountID ?? "") ?? 0)),
                  ("token", Self.jsonString(
                      session?.kugouToken ?? "")),
              ])) else {
            noteLoginProbe("register_dev fail badresp")
            return nil
        }
        let bodyText = cipher.base64EncodedString()
        // v150：上游 cookie 口径——已登录时默认参数带
        // token/userid（此前只进 p 不进 query，与上游
        // request.js 不符，签名覆盖面也不同）。
        var query = Self.defaultParams(
            dfid: "-", mid: mid,
            token: session?.kugouToken ?? "",
            userid: session?.accountID ?? "")
        query["part"] = "1"
        query["platid"] = "1"
        query["p"] = p
        query["signature"] = Self.signature(query, body: bodyText)
        guard let url = Self.makeURL(
            "https://userservice.kugou.com/risk/v3/r_register_dev",
            query: query.keys.sorted().map { ($0, query[$0] ?? "") })
        else { return nil }
        var headers = Self.headers(
            dfid: "-", mid: mid, userAgent: Self.androidUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "text/plain"
        do {
            let (raw, http) = try await rawRequestFull(
                method: "POST", url: url, headers: headers,
                body: bodyText)
            // v150 真值表（register 回包形状，先表后码）：
            // | 回包 | 解析路 | 期望 |
            // | 明文 JSON | 直读 | status/dfid |
            // | base64 密文文本 | b64 解码后 AES 解 | 同上 |
            // | 原始密文字节 | 直接 AES 解 | 同上 |
            // 上游 register_dev.js 用 arraybuffer 收包再
            // base64 转码解密，只对原始字节成立；此前只
            // 试前两路，原始字节经 UTF8 转 String 即损坏
            // → badresp、dfid 恒 "-"（v148 实证），取址
            // 无 dfid 被服务端要求验证。三路都试，探针
            // 记 via/http/len/首字节类定音，不记内容。
            let text = String(decoding: raw, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var json = Self.parseJSON(Data(text.utf8))
            var via = "json"
            if json == nil,
               let cipherData = Data(base64Encoded: text),
               let plain = Self.aesCBC(
                   cipherData, key: encryptKey,
                   iv: encryptIV, encrypt: false),
               let parsed = Self.parseJSON(plain) {
                json = parsed
                via = "b64"
            }
            if json == nil {
                var start = raw.startIndex
                var end = raw.endIndex
                let blanks: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
                while start < end, blanks.contains(raw[start]) {
                    start += 1
                }
                while end > start, blanks.contains(raw[end - 1]) {
                    end -= 1
                }
                let trimmedRaw = Data(raw[start..<end])
                if let plain = Self.aesCBC(
                       trimmedRaw, key: encryptKey,
                       iv: encryptIV, encrypt: false),
                   let parsed = Self.parseJSON(plain) {
                    json = parsed
                    via = "raw"
                }
            }
            guard let json else {
                let headClass: String
                if let first = raw.first {
                    if first == 0x7B { headClass = "brace" }
                    else if (0x30...0x39).contains(first)
                        || (0x41...0x5A).contains(first)
                        || (0x61...0x7A).contains(first)
                        || first == 0x2B || first == 0x2F {
                        headClass = "b64"
                    } else { headClass = "bin" }
                } else { headClass = "empty" }
                noteLoginProbe(
                    "register_dev fail badresp http=\(http)"
                    + " len=\(raw.count) head=\(headClass)")
                return nil
            }
            let dfid = Self.firstText(
                Self.obj(json, "data"), ["dfid"])
            if Self.num(json, "status") == 1,
               !dfid.isEmpty, dfid != "-" {
                noteLoginProbe(
                    "register_dev ok via=\(via) http=\(http)")
                return dfid
            }
            noteLoginProbe(
                "register_dev fail http=\(http) via=\(via)"
                + " status=\(Self.num(json, "status"))"
                + " code=\(Self.num(json, "error_code"))"
                + " keys="
                + json.keys.sorted().prefix(8)
                    .joined(separator: ","))
            return nil
        } catch {
            noteLoginProbe("register_dev fail network")
            return nil
        }
    }

    // MARK: - 登录 / 续期 / 每日 VIP

    private static func maskedMobile(_ mobile: String) -> String {
        guard mobile.count == 11 else { return "*****" }
        return String(mobile.prefix(2)) + "*****"
            + String(mobile.suffix(1))
    }

    private func loginTransport(
        path: String, bodyText: String,
        query: [String: String], headers: [String: String],
        endpoints: [(label: String, base: String, router: String?)],
        probePrefix: String
    ) async throws -> [String: Any] {
        var lastError: Error?
        for endpoint in endpoints {
            guard let url = Self.makeURL(
                endpoint.base + path,
                query: query.keys.sorted()
                    .map { ($0, query[$0] ?? "") }) else { continue }
            var attemptHeaders = headers
            if let router = endpoint.router {
                attemptHeaders["x-router"] = router
            }
            do {
                let data = try await rawRequest(
                    method: "POST", url: url,
                    headers: attemptHeaders, body: bodyText)
                guard let json = Self.parseJSON(data) else {
                    throw KugouLiteError.message(
                        "酷狗概念版登录响应不可解析")
                }
                return json
            } catch {
                lastError = error
                noteLoginProbe("\(probePrefix) \(endpoint.label) error")
            }
        }
        throw lastError ?? KugouLiteError.message("酷狗概念版登录失败")
    }

    func sendMobileCode(mobile: String) async throws {
        noteLoginProbe("sendcode start \(Self.maskedMobile(mobile))")
        let identity = await deviceIdentity()
        let bodyText = Self.jsonObject([
            ("businessid", "5"),
            ("mobile", Self.jsonString(mobile)),
            ("plat", "3"),
        ])
        var query = Self.defaultParams(
            dfid: identity.dfid, mid: identity.mid)
        query["signature"] = Self.signature(query, body: bodyText)
        var headers = Self.headers(
            dfid: identity.dfid, mid: identity.mid,
            userAgent: Self.loginUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "application/json"
        let json = try await loginTransport(
            path: "/v7/send_mobile_code", bodyText: bodyText,
            query: query, headers: headers,
            endpoints: [
                ("gw-https", Self.gatewayBase, "login.user.kugou.com"),
                ("login-http", "http://login.user.kugou.com", nil),
            ], probePrefix: "sendcode")
        guard Self.num(json, "status") == 1 else {
            let code = Self.num(json, "error_code")
            noteLoginProbe("sendcode fail code=\(code)")
            let message = Self.firstText(
                json, ["error_msg", "error", "msg", "message"])
            throw KugouLiteError.message(
                message.isEmpty
                    ? "酷狗概念版验证码发送失败（错误码 \(code)）"
                    : message)
        }
        noteLoginProbe("sendcode ok")
    }

    private static func tempKeyPair(
    ) -> (tempKey: String, key: String, iv: String) {
        let tempKey = String(
            (0..<16).map { _ in
                "abcdefghijklmnopqrstuvwxyz0123456789"
                    .randomElement() ?? "a"
            })
        let key = String(md5Hex(tempKey).prefix(32))
        return (tempKey, key, String(key.suffix(16)))
    }

    private static func liteT1(nowMs: Int64, oldT1: String) -> String {
        let plain = "\(oldT1)|\(nowMs)"
        guard let cipher = aesCBC(
            Data(plain.utf8),
            key: "5e4ef500e9597fe004bd09a46d8add98",
            iv: "04bd09a46d8add98", encrypt: true)
        else { return "" }
        return hexString(cipher)
    }

    private func liteT2(
        guid: String, identity: (dfid: String, mid: String, guid: String),
        nowMs: Int64
    ) -> String {
        let mac = Self.md5Hex(guid + "mac")
        let dev = Self.md5Hex(guid + "dev")
        let plain = "\(guid)|0f607264fc6318a92b9e13c65db7cd3c"
            + "|\(mac)|\(dev)|\(nowMs)"
        guard let cipher = Self.aesCBC(
            Data(plain.utf8),
            key: "fd14b35e3f81af3817a20ae7adae7020",
            iv: "17a20ae7adae7020", encrypt: true)
        else { return "" }
        return Self.hexString(cipher)
    }

    /// 短信登录：成功组 MusicSession 落盘并回会话。
    func loginByVerifyCode(
        mobile: String, code: String
    ) async throws -> MusicSession {
        noteLoginProbe("login start \(Self.maskedMobile(mobile))")
        let identity = await deviceIdentity()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let plain = Self.jsonObject([
            ("mobile", Self.jsonString(mobile)),
            ("code", Self.jsonString(code)),
        ])
        let pair = Self.tempKeyPair()
        guard let paramsData = Self.aesCBC(
                Data(plain.utf8), key: pair.key, iv: pair.iv,
                encrypt: true),
              let pk = Self.rsaRawEncryptHex(Self.jsonObject([
                  ("clienttime_ms", String(nowMs)),
                  ("key", Self.jsonString(pair.tempKey)),
              ])) else {
            throw KugouLiteError.message("酷狗概念版登录加密失败")
        }
        let signKey = Self.md5Hex(
            String(Self.appID) + Self.androidSalt
            + Self.clientVer + String(nowMs))
        let dev = Self.md5Hex(identity.guid + "dev")
        let bodyText = Self.jsonObject([
            ("plat", "1"),
            ("support_multi", "1"),
            ("t1", Self.jsonString(Self.liteT1(nowMs: nowMs, oldT1: ""))),
            ("t2", Self.jsonString(liteT2(
                guid: identity.guid, identity: identity, nowMs: nowMs))),
            ("clienttime_ms", String(nowMs)),
            ("mobile", Self.jsonString(Self.maskedMobile(mobile))),
            ("key", Self.jsonString(signKey)),
            ("pk", Self.jsonString(pk.uppercased())),
            ("params", Self.jsonString(Self.hexString(paramsData))),
            ("dfid", Self.jsonString(
                identity.dfid == "-"
                    ? String((0..<24).map { _ in
                        "abcdefghijklmnopqrstuvwxyz0123456789"
                            .randomElement() ?? "a" })
                    : identity.dfid)),
            ("dev", Self.jsonString(dev)),
            ("gitversion", Self.jsonString("5f0b7c4")),
        ])
        var query = Self.defaultParams(
            dfid: identity.dfid, mid: identity.mid)
        query["signature"] = Self.signature(query, body: bodyText)
        var headers = Self.headers(
            dfid: identity.dfid, mid: identity.mid,
            userAgent: Self.loginUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "application/json"
        headers["support-calm"] = "1"
        let json = try await loginTransport(
            path: "/v7/login_by_verifycode", bodyText: bodyText,
            query: query, headers: headers,
            endpoints: [
                ("retry-https",
                 "https://loginserviceretry.kugou.com", nil),
                ("gw-https", Self.gatewayBase, "login.user.kugou.com"),
                ("login-http", "http://login.user.kugou.com", nil),
            ], probePrefix: "login")
        guard Self.num(json, "status") == 1 else {
            let failCode = Self.num(json, "error_code")
            noteLoginProbe("login fail code=\(failCode)")
            let message = Self.firstText(
                json, ["error_msg", "error", "msg", "message"])
            throw KugouLiteError.message(
                message.isEmpty
                    ? "酷狗概念版登录失败（错误码 \(failCode)）"
                    : message)
        }
        let session = try acceptLoginResponse(
            json, pair: pair, identity: identity)
        noteLoginProbe("login ok platform=lite")
        return session
    }

    private func acceptLoginResponse(
        _ json: [String: Any],
        pair: (tempKey: String, key: String, iv: String),
        identity: (dfid: String, mid: String, guid: String)
    ) throws -> MusicSession {
        let data = Self.obj(json, "data")
        var token = Self.str(data, "token")
        var userid = Self.str(data, "userid")
        var nickname = Self.firstText(
            data, ["nickname", "nick_name", "username"])
        var t1 = Self.str(data, "t1")
        let secuParams = Self.str(data, "secu_params")
        if !secuParams.isEmpty,
           let cipher = Self.dataFromHex(secuParams),
           let plainData = Self.aesCBC(
               cipher, key: pair.key, iv: pair.iv, encrypt: false),
           let parsed = Self.parseJSON(plainData) {
            if token.isEmpty { token = Self.str(parsed, "token") }
            if userid.isEmpty { userid = Self.str(parsed, "userid") }
            if nickname.isEmpty {
                nickname = Self.firstText(
                    parsed, ["nickname", "username"])
            }
            if t1.isEmpty { t1 = Self.str(parsed, "t1") }
        }
        guard !token.isEmpty, !userid.isEmpty, userid != "0" else {
            noteLoginProbe("login fail badresp")
            throw KugouLiteError.message("酷狗概念版登录响应缺 token")
        }
        if !t1.isEmpty {
            defaults.set(t1, forKey: "juhe.kgl.t1")
        }
        defaults.set(
            Date().timeIntervalSince1970,
            forKey: "juhe.kgl.lastRefresh")
        expiredFlag = false
        var session = MusicSession(
            source: .kugouLite, accountID: userid, server: nil,
            provider: nil, revision: 1, credential: token,
            expiresAt: nil)
        session.displayName = nickname.isEmpty ? nil : nickname
        session.kugouToken = token
        session.kugouMid = identity.mid
        session.kugouDfid = identity.dfid
        SessionStore.shared.save(session)
        return session
    }

    /// 冷启动续期（>24h）+ 每日 VIP 自动领（日期门）。
    func refreshAndClaimDailyIfNeeded() async {
        guard let session = SessionStore.shared
                .session(for: .kugouLite),
              !(session.kugouToken ?? "").isEmpty,
              !expiredFlag else { return }
        let last = defaults.double(forKey: "juhe.kgl.lastRefresh")
        if Date().timeIntervalSince1970 - last > 24 * 3600 {
            await refreshToken(session: session)
        }
        await claimDailyVIP()
    }

    private func refreshToken(session: MusicSession) async {
        let identity = await deviceIdentity()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let nowSec = Int64(Date().timeIntervalSince1970)
        let p3Plain = Self.jsonObject([
            ("clienttime", String(nowSec)),
            ("token", Self.jsonString(session.kugouToken ?? "")),
        ])
        let pair = Self.tempKeyPair()
        guard let p3Data = Self.aesCBC(
                Data(p3Plain.utf8),
                key: "c24f74ca2820225badc01946dba4fdf7",
                iv: "adc01946dba4fdf7", encrypt: true),
              let paramsData = Self.aesCBC(
                Data("{}".utf8), key: pair.key, iv: pair.iv,
                encrypt: true),
              let pk = Self.rsaRawEncryptHex(Self.jsonObject([
                  ("clienttime_ms", String(nowMs)),
                  ("key", Self.jsonString(pair.tempKey)),
              ])) else { return }
        let oldT1 = defaults.string(forKey: "juhe.kgl.t1") ?? ""
        let bodyText = Self.jsonObject([
            ("dfid", Self.jsonString(identity.dfid)),
            ("plat", "1"),
            ("t1", Self.jsonString(
                Self.liteT1(nowMs: nowMs, oldT1: oldT1))),
            ("t2", Self.jsonString(liteT2(
                guid: identity.guid, identity: identity, nowMs: nowMs))),
            ("t3", Self.jsonString("MCwwLDAsMCwwLDAsMCwwLDA=")),
            ("userid", Self.jsonString(session.accountID)),
            ("clienttime_ms", String(nowMs)),
            ("p3", Self.jsonString(Self.hexString(p3Data))),
            ("pk", Self.jsonString(pk.uppercased())),
            ("params", Self.jsonString(Self.hexString(paramsData))),
            ("dev", Self.jsonString(
                Self.md5Hex(identity.guid + "dev"))),
        ])
        var query = Self.defaultParams(
            dfid: identity.dfid, mid: identity.mid)
        query["signature"] = Self.signature(query, body: bodyText)
        var headers = Self.headers(
            dfid: identity.dfid, mid: identity.mid,
            userAgent: Self.loginUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "application/json"
        headers["support-calm"] = "1"
        do {
            let json = try await loginTransport(
                path: "/v5/login_by_token", bodyText: bodyText,
                query: query, headers: headers,
                endpoints: [
                    ("gw-https", Self.gatewayBase,
                     "login.user.kugou.com"),
                    ("login-http", "http://login.user.kugou.com", nil),
                ], probePrefix: "refresh")
            guard Self.num(json, "status") == 1 else {
                let code = Self.num(json, "error_code")
                noteAuthProbe("refresh fail code=\(code)")
                if [20010, 20017, 20018].contains(code) {
                    expiredFlag = true
                }
                return
            }
            _ = try acceptLoginResponse(
                json, pair: pair, identity: identity)
            noteAuthProbe("refresh ok")
        } catch {
            noteAuthProbe("refresh fail network")
        }
    }

    /// v153：上次免费 VIP 领取尝试时刻（内存节流，
    /// 未确认领取时播放路径可重试，但不每首歌都打
    /// 两程网关）。lock 护（启动/登录/播放并发调）。
    private var lastVipClaimAttempt: Date?

    /// 今日免费 VIP 是否已确认领取（探针/文案判读）。
    var vipClaimedToday: Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return defaults.string(forKey: "juhe.kgl.vipClaimDay")
            == formatter.string(from: Date())
    }

    /// 每日免费 VIP：领一天 + 升级畅听，日期门防重复。
    /// v153 真值表（此前 receive/upgrade 回什么码都
    /// 标记今日已领，领取实际失败也全天不再重试，
    /// 会员歌全天误报「会员/版权/下架」）：
    /// | receive status | upgrade status | 标记已领 |
    /// | 1 | 任意 | 是 |
    /// | 非1 | 1 | 是（升级成功即权益在） |
    /// | 非1 | 非1 | 否，探针记两码，10 分钟后
    ///   播放/启动路径可再试 |
    /// | 网络抛错 | — | 否，同上节流 |
    /// 已领日直接回（播放路径每首调用也零成本）。
    func claimDailyVIP() async {
        guard let session = SessionStore.shared
                .session(for: .kugouLite),
              !(session.kugouToken ?? "").isEmpty else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        guard defaults.string(forKey: "juhe.kgl.vipClaimDay")
                != today else { return }
        lock.lock()
        let throttled = lastVipClaimAttempt.map {
            Date().timeIntervalSince($0) < 600
        } ?? false
        if !throttled { lastVipClaimAttempt = Date() }
        lock.unlock()
        guard !throttled else {
            noteAuthProbe("vip claim throttled unconfirmed")
            return
        }
        do {
            let receive = try await gateway(
                method: "POST",
                path: "/youth/v1/recharge/receive_vip_listen_song",
                router: nil,
                extraQuery: [
                    "source_id": "90139", "receive_day": today,
                ],
                body: "", session: session,
                contentType: "application/x-www-form-urlencoded")
            let receiveCode = Self.num(receive, "error_code")
            noteAuthProbe(
                "vip receive status=\(Self.num(receive, "status"))"
                + " code=\(receiveCode)")
            let upgrade = try await gateway(
                method: "POST",
                path: "/youth/v1/listen_song/upgrade_vip_reward",
                router: nil,
                extraQuery: [
                    "kugouid": session.accountID, "ad_type": "1",
                ],
                body: "", session: session,
                contentType: "application/x-www-form-urlencoded")
            noteAuthProbe(
                "vip upgrade status=\(Self.num(upgrade, "status"))"
                + " code=\(Self.num(upgrade, "error_code"))")
            if Self.num(receive, "status") == 1
                || Self.num(upgrade, "status") == 1 {
                defaults.set(today, forKey: "juhe.kgl.vipClaimDay")
                noteAuthProbe("vip claim confirmed day=\(today)")
            } else {
                noteAuthProbe(
                    "vip claim unconfirmed recv=\(receiveCode)"
                    + " up=\(Self.num(upgrade, "error_code"))"
                    + " retry-after-10m")
            }
        } catch {
            noteAuthProbe("vip claim fail network")
        }
    }

    // MARK: - 歌曲解析（多形状兼容）

    /// v151 歌名音频后缀清洗（真机实证：收藏/取址
    /// fileName 形如「歌手 - 阿拉斯加海湾.mp3」，后缀
    /// 进了显示名，严格匹配归一只去标点、留「mp3」
    /// 三字母，救援与搜索严格区双双对不上）。
    /// 真值表（先表后码）：
    /// | 输入 | 输出 |
    /// | 阿拉斯加海湾.mp3 | 阿拉斯加海湾 |
    /// | Song.FLAC / Song.m4a | Song（大小写不敏感） |
    /// | Song.mp3.mp3 | Song（循环剥） |
    /// | Song.mp3 （尾空格） | Song |
    /// | .mp3（剥完为空） | .mp3（原样，不造空名） |
    /// | Mr. Big / 歌名.终章 | 原样（非音频后缀不剥） |
    /// 显示（parseSong 落 title）与严格匹配归一
    /// （PlaybackService.titleParts）共用本函数，
    /// 存量队列/收藏里的旧后缀名靠归一侧兜住。
    static func strippedAudioExtension(
        _ title: String
    ) -> String {
        let exts: Set<String> = [
            "mp3", "flac", "m4a", "aac", "ogg", "opus",
            "wav", "ape", "wma", "alac", "aiff", "mp4",
        ]
        var out = title.trimmingCharacters(in: .whitespaces)
        while let dot = out.lastIndex(of: ".") {
            let ext = out[out.index(after: dot)...]
                .lowercased()
            guard exts.contains(ext) else { break }
            let stripped = String(out[..<dot])
                .trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { break }
            out = stripped
        }
        return out
    }

    static func parseSong(_ rawItem: [String: Any]) -> Song? {
        // v152：对照安卓 KgLiteApi.trackToSong/mergeRow
        // ——搜索/收藏行可能是 base+audio_info+顶层
        // 三层形状，album_id 还可能只在 album_info
        // 嵌套里。此前只读顶层，收藏条目 album_id/
        // album_audio_id 缺失落 "0"，tracker 按 0
        // 取址易被拒。合并序 base→audio_info→顶层
        // （顶层优先，同安卓），再读字段。
        var item = obj(rawItem, "base")
        for (key, value) in obj(rawItem, "audio_info") {
            item[key] = value
        }
        for (key, value) in rawItem { item[key] = value }
        let hash = firstText(
            item, ["hash", "FileHash", "file_hash", "Hash",
                   "HASH", "audio_hash", "hash_128"])
            .lowercased()
        guard !hash.isEmpty else { return nil }
        var title = firstText(
            item, ["songname", "SongName", "name", "title",
                   "audio_name", "filename", "FileName"])
        var artist = firstText(
            item, ["singername", "SingerName", "author_name",
                   "singer", "artist", "author"])
        if artist.isEmpty, title.contains(" - ") {
            let parts = title.components(separatedBy: " - ")
            if parts.count >= 2 {
                artist = parts[0]
                title = parts.dropFirst().joined(separator: " - ")
            }
        }
        // v151：fileName 兜底时 title 带 .mp3 等后缀，
        // 显示与严格匹配都不要（真值表见上）。
        title = strippedAudioExtension(title)
        artist = artist.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        let album = firstText(
            item, ["album_name", "AlbumName", "albumname", "album"])
        var duration = Double(num(
            item, "duration"))
        if duration == 0 { duration = Double(num(item, "timelen")) }
        if duration > 10000 { duration /= 1000 }
        var cover = firstText(
            item, ["img", "Image", "image", "cover", "album_img",
                   "sizable_cover", "imgurl"])
        cover = cover.replacingOccurrences(of: "{size}", with: "400")
        var song = Song(
            id: hash, title: title,
            artist: artist.isEmpty ? "未知歌手" : artist,
            album: album.isEmpty ? nil : album,
            source: .kugouLite, duration: duration,
            coverURL: Song.normalizedCoverURL(cover))
        var albumID = firstText(
            item, ["album_id", "AlbumID", "albumid"])
        if albumID.isEmpty || albumID == "0" {
            let albumInfo = obj(item, "album_info").isEmpty
                ? obj(item, "albuminfo") : obj(item, "album_info")
            albumID = firstText(
                albumInfo, ["album_id", "AlbumID", "albumid", "id"])
        }
        // "0" 视同缺失存 nil，取址回填判定才认得出。
        song.kugouAlbumID =
            (albumID.isEmpty || albumID == "0") ? nil : albumID
        let audioID = firstText(
            item, ["album_audio_id", "MixSongID", "mixsongid",
                   "audio_id", "albumAudioId", "Audioid",
                   "add_mixsongid"])
        song.kugouAlbumAudioID =
            (audioID.isEmpty || audioID == "0") ? nil : audioID
        let fileID = firstText(item, ["fileid", "file_id", "FileId"])
        song.mediaMid = fileID.isEmpty ? nil : fileID
        let addTime = num(item, "addtime")
        if addTime > 0 {
            song.favoriteTime = addTime > 4_102_444_800
                ? Int64(addTime) : Int64(addTime) * 1000
        }
        return song
    }

    private static func deepSongItems(
        _ value: Any, depth: Int = 0
    ) -> [[String: Any]] {
        guard depth <= 5 else { return [] }
        if let array = value as? [[String: Any]] {
            let songs = array.filter { parseSong($0) != nil }
            if !songs.isEmpty { return songs }
            for item in array {
                let found = deepSongItems(item, depth: depth + 1)
                if !found.isEmpty { return found }
            }
            return []
        }
        if let dict = value as? [String: Any] {
            for key in ["lists", "list", "info", "data", "songs",
                        "items", "result", "songlist"] {
                if let nested = dict[key] {
                    let found = deepSongItems(
                        nested, depth: depth + 1)
                    if !found.isEmpty { return found }
                }
            }
            for nested in dict.values {
                let found = deepSongItems(nested, depth: depth + 1)
                if !found.isEmpty { return found }
            }
        }
        return []
    }

    // MARK: - 搜索

    func search(keyword: String) async throws -> [Song] {
        try await searchPage(keyword: keyword, page: 1)
    }

    func searchAll(keyword: String) async throws -> [Song] {
        var collected: [Song] = []
        var seen = Set<String>()
        for page in 1...10 {
            let songs = try await searchPage(
                keyword: keyword, page: page)
            for song in songs where !seen.contains(song.id) {
                seen.insert(song.id)
                collected.append(song)
            }
            if songs.count < 30 { break }
        }
        return collected
    }

    /// v153：行 privilege 原始值（顶层/base/audio_info
    /// 三层找，缺失回 nil）。口径未实证（0=免费为
    /// 常见说法但不据此拦截/放行），只进探针，
    /// 真机样本攒够再定判读，不臆造。
    static func rawPrivilege(_ rawItem: [String: Any]) -> Int? {
        for dict in [rawItem, obj(rawItem, "base"),
                     obj(rawItem, "audio_info")] {
            if dict["privilege"] != nil {
                return num(dict, "privilege")
            }
        }
        return nil
    }

    private func searchRawItems(
        keyword: String, page: Int
    ) async throws -> (items: [[String: Any]],
                       json: [String: Any]) {
        let session = SessionStore.shared.session(for: .kugouLite)
        let json = try await gateway(
            method: "GET", path: "/v2/search/song",
            router: "complexsearch.kugou.com",
            extraQuery: [
                "keyword": keyword, "page": String(page),
                "pagesize": "30", "platform": "AndroidFilter",
                "iscorrection": "1", "privilegefilter": "0",
                "area_code": "1", "dopicfull": "1",
            ],
            body: nil, session: session, clientVer: "201")
        return (Self.deepSongItems(json), json)
    }

    private func searchPage(
        keyword: String, page: Int
    ) async throws -> [Song] {
        let (items, json) = try await searchRawItems(
            keyword: keyword, page: page)
        var out: [Song] = []
        var seen = Set<String>()
        for item in items {
            guard let song = Self.parseSong(item),
                  !seen.contains(song.id) else { continue }
            seen.insert(song.id)
            out.append(song)
        }
        // v153：privilege 分布进探针（0/正/缺失三桶），
        // 与取址成败对照定口径，不据此过滤结果。
        var privZero = 0, privPos = 0, privMiss = 0
        for item in items {
            switch Self.rawPrivilege(item) {
            case .some(0): privZero += 1
            case .some: privPos += 1
            case .none: privMiss += 1
            }
        }
        noteAuthProbe(
            "search ok count=\(out.count) status="
            + "\(Self.num(json, "status")) code="
            + "\(Self.num(json, "error_code"))"
            + " priv0=\(privZero) privN=\(privPos)"
            + " privMiss=\(privMiss)")
        if out.isEmpty, Self.num(json, "error_code") != 0 {
            throw KugouLiteError.message(
                "酷狗概念版搜索失败（错误码 "
                + "\(Self.num(json, "error_code"))）")
        }
        return out
    }

    // MARK: - 收藏

    private func fetchLikedPlaylist(
        session: MusicSession
    ) async throws -> [String: Any] {
        var page = 1
        var fallback: [String: Any]?
        var seenListIDs = Set<String>()
        // v152：同收藏分页病——服务端每页回数小于
        // 请求 30 时不许误停，无新歌单/空页才停。
        while page <= 20 {
            let body = Self.jsonObject([
                ("userid", Self.jsonString(session.accountID)),
                ("token", Self.jsonString(session.kugouToken ?? "")),
                ("total_ver", "979"), ("type", "2"),
                ("page", String(page)), ("pagesize", "30"),
            ])
            let json = try await gateway(
                method: "POST", path: "/v7/get_all_list",
                router: "cloudlist.service.kugou.com",
                extraQuery: [
                    "plat": "1", "userid": session.accountID,
                    "token": session.kugouToken ?? "",
                ],
                body: body, session: session)
            let data = Self.obj(json, "data")
            var lists = Self.arr(data, "info")
            if lists.isEmpty { lists = Self.arr(data, "list") }
            if lists.isEmpty { lists = Self.arr(json, "data") }
            if lists.isEmpty {
                noteAuthProbe(
                    "playlists empty keys="
                    + data.keys.sorted().joined(separator: ","))
                break
            }
            var newLists = 0
            for list in lists {
                let listID = Self.playlistID(list)
                if !listID.isEmpty,
                   seenListIDs.insert(listID).inserted {
                    newLists += 1
                }
                let name = Self.firstText(
                    list, ["name", "listname", "title"])
                if name.contains("我喜欢") || name.contains("喜欢的音乐") {
                    return list
                }
                if fallback == nil, Self.num(list, "type") == 0 {
                    fallback = list
                }
            }
            noteAuthProbe(
                "playlists page=\(page) items=\(lists.count)"
                + " new=\(newLists)")
            if newLists == 0 { break }
            page += 1
        }
        if let fallback { return fallback }
        throw KugouLiteError.message(
            "酷狗概念版未返回我喜欢歌单，收藏同步失败")
    }

    private static func playlistID(
        _ list: [String: Any]
    ) -> String {
        firstText(
            list, ["listid", "list_id", "id",
                   "global_collection_id"])
    }

    func likedSongs(session: MusicSession) async throws
        -> (songs: [Song], total: Int, claimName: String) {
        do {
            let liked = try await fetchLikedPlaylist(session: session)
            let listID = Self.playlistID(liked)
            guard !listID.isEmpty else {
                throw KugouLiteError.message(
                    "酷狗概念版我喜欢歌单缺 id")
            }
            defaults.set(listID, forKey: "juhe.kgl.likedListId")
            var songs: [Song] = []
            var seen = Set<String>()
            var page = 1
            var serverTotal = 0
            // v152 分页真值表（咪咕 166 首只拉 50 的
            // 同病核对）：服务端实际每页回数可小于
            // 请求 pagesize=300（如只回 50），此前
            // items.count<300 即停，第一页就截断。
            // | 本页 | 期望 |
            // | added>0 且未达 total | 继续翻页 |
            // | added==0（空页/全重复） | 停 |
            // | total>0 且已拉满 | 停 |
            // | total 缺失 | 靠 added==0 停，上限
            //   100 页防死循环（50/页可拉 5000） |
            while page <= 100 {
                let body = Self.jsonObject([
                    ("listid", Self.jsonString(listID)),
                    ("userid", Self.jsonString(session.accountID)),
                    ("type", "0"), ("page", String(page)),
                    ("pagesize", "300"), ("area_code", "1"),
                    ("allplatform", "1"), ("show_cover", "1"),
                    ("token", Self.jsonString(
                        session.kugouToken ?? "")),
                ])
                let json = try await gateway(
                    method: "POST",
                    path: "/v4/get_list_all_file_v3",
                    router: "cloudlist.service.kugou.com",
                    body: body, session: session)
                let items = Self.deepSongItems(json)
                var added = 0
                for item in items {
                    guard let song = Self.parseSong(item),
                          !seen.contains(song.id) else { continue }
                    seen.insert(song.id)
                    songs.append(song)
                    added += 1
                }
                let data = Self.obj(json, "data")
                let pageTotal = max(
                    Self.num(data, "total"),
                    Self.num(data, "count"),
                    Self.num(json, "total"))
                if pageTotal > 0 { serverTotal = pageTotal }
                noteAuthProbe(
                    "liked page=\(page) items=\(items.count)"
                    + " added=\(added) got=\(songs.count)"
                    + " total=\(serverTotal)")
                if added == 0 { break }
                if serverTotal > 0,
                   songs.count >= serverTotal { break }
                page += 1
            }
            // v148：无 addtime 的条目不再重打 now-i 伪时间
            // （同汽水/咪咕，会整列压顶）；留 nil 走组装层
            // 首次见面打戳持久化。
            let claim = Self.firstText(
                liked, ["name", "listname", "title"])
            noteLikedProbe(
                "ok count=\(songs.count) total=\(serverTotal)"
                + " pages=\(page) claim=\(claim)")
            return (songs, songs.count, claim)
        } catch {
            noteLikedProbe("fail \(error.localizedDescription)")
            throw error
        }
    }

    func likedFingerprint(session: MusicSession) async -> String? {
        lock.lock()
        if let cached = fingerprintCache,
           Date().timeIntervalSince(cached.at) < 30 {
            lock.unlock()
            return cached.value
        }
        lock.unlock()
        guard let liked = try? await fetchLikedPlaylist(
            session: session) else { return nil }
        let count = Self.num(liked, "count")
        let value = "c\(count)|\(Self.playlistID(liked))"
        lock.lock()
        fingerprintCache = (value, Date())
        lock.unlock()
        return value
    }

    func setCollected(
        song: Song, collected: Bool, session: MusicSession
    ) async throws {
        let liked = try await fetchLikedPlaylist(session: session)
        let listID = Self.playlistID(liked)
        guard !listID.isEmpty else {
            throw KugouLiteError.message("酷狗概念版我喜欢歌单缺 id")
        }
        if collected {
            let item = Self.jsonObject([
                ("number", "1"),
                ("name", Self.jsonString(
                    "\(song.artist) - \(song.title)")),
                ("hash", Self.jsonString(song.id)),
                ("size", "0"), ("sort", "0"), ("timelen", "0"),
                ("bitrate", "0"),
                ("album_id", Self.jsonString(
                    song.kugouAlbumID ?? "0")),
                ("mixsongid", Self.jsonString(
                    song.kugouAlbumAudioID ?? "0")),
            ])
            let body = Self.jsonObject([
                ("userid", Self.jsonString(session.accountID)),
                ("token", Self.jsonString(session.kugouToken ?? "")),
                ("listid", Self.jsonString(listID)),
                ("list_ver", "0"), ("type", "0"),
                ("slow_upload", "1"),
                ("scene", Self.jsonString("false;null")),
                ("data", "[\(item)]"),
            ])
            let json = try await gateway(
                method: "POST",
                path: "/cloudlist.service/v6/add_song",
                router: "cloudlist.service.kugou.com",
                extraQuery: [
                    "last_time": String(
                        Int64(Date().timeIntervalSince1970)),
                    "last_area": "gztx",
                    "userid": session.accountID,
                    "token": session.kugouToken ?? "",
                ],
                body: body, session: session)
            noteAuthProbe(
                "like add status=\(Self.num(json, "status"))"
                + " code=\(Self.num(json, "error_code"))")
        } else {
            let current = try await likedSongs(session: session)
            guard let target = current.songs.first(
                where: { $0.id == song.id }),
                  let fileID = target.mediaMid, !fileID.isEmpty
            else {
                throw KugouLiteError.message(
                    "酷狗概念版取消收藏缺 fileid，稍后重试")
            }
            let item = Self.jsonObject([
                ("fileid", Self.jsonString(fileID)),
            ])
            let body = Self.jsonObject([
                ("listid", Self.jsonString(listID)),
                ("userid", Self.jsonString(session.accountID)),
                ("data", "[\(item)]"), ("type", "0"),
                ("token", Self.jsonString(session.kugouToken ?? "")),
                ("list_ver", "0"),
            ])
            let json = try await gateway(
                method: "POST", path: "/v4/delete_songs",
                router: "cloudlist.service.kugou.com",
                body: body, session: session)
            noteAuthProbe(
                "like delete status=\(Self.num(json, "status"))"
                + " code=\(Self.num(json, "error_code"))")
        }
        let verify = try await likedSongs(session: session)
        let present = verify.songs.contains { $0.id == song.id }
        guard present == collected else {
            throw KugouLiteError.message(
                "酷狗概念版收藏未确认：服务端列表尚未更新")
        }
        noteAuthProbe("like confirmed value=\(present ? 1 : 0)")
    }

    // MARK: - 取址 / 歌词

    /// v150 取址探针形状：顶层键 + data 键（截断），
    /// 只记形状不记值/凭证/完整 URL。
    private static func probeKeys(
        _ json: [String: Any]
    ) -> String {
        let top = json.keys.sorted().prefix(10)
            .joined(separator: ",")
        let data = obj(json, "data")
        if data.isEmpty { return top.isEmpty ? "-" : top }
        return top + "/data:" + data.keys.sorted().prefix(8)
            .joined(separator: ",")
    }

    /// 取址专用 dfid：真 dfid 用真；register 未成
    /// （"-"）用持久随机 24 位（上游 song_url_auth
    /// _merge 的 cookie 默认口径），探针标 rand 定音，
    /// 不冒充已注册。登录 body 此前已同口径。
    private func effectiveDfid(
        _ identity: (dfid: String, mid: String, guid: String)
    ) -> (dfid: String, kind: String) {
        if !identity.dfid.isEmpty, identity.dfid != "-" {
            return (identity.dfid, "real")
        }
        var fake = defaults.string(
            forKey: "juhe.kgl.dfidFallback") ?? ""
        if fake.count != 24 {
            fake = String((0..<24).map { _ in
                "abcdefghijklmnopqrstuvwxyz0123456789"
                    .randomElement() ?? "a"
            })
            defaults.set(fake, forKey: "juhe.kgl.dfidFallback")
        }
        return (fake, "rand")
    }

    /// auth 链单步（user_verify / authorization）：
    /// 安卓签名 GET 网关 + x-router，逐程探针记
    /// http/status/code/len/keys；非 2xx 或网络错回
    /// nil 落下一程，不抛（v148 的 404 死在哪一步
    /// 靠此定音）。上游 baseURL 为 http 网关，ATS
    /// 只放行 login 域，故仍走 https 网关。
    private func authStep(
        label: String, path: String, router: String?,
        extra: [String: String], clientVer: String,
        session: MusicSession?,
        identity: (dfid: String, mid: String, guid: String),
        dfid: String
    ) async -> [String: Any]? {
        var query = Self.defaultParams(
            dfid: dfid, mid: identity.mid,
            clientVer: clientVer,
            token: session?.kugouToken ?? "",
            userid: session?.accountID ?? "")
        for (name, value) in extra { query[name] = value }
        query["signature"] = Self.signature(query, body: "")
        guard let url = Self.makeURL(
            Self.gatewayBase + path,
            query: query.keys.sorted()
                .map { ($0, query[$0] ?? "") })
        else {
            noteAuthProbe("play \(label) fail badurl")
            return nil
        }
        let headers = Self.headers(
            dfid: dfid, mid: identity.mid,
            userAgent: Self.androidUA,
            clienttime: query["clienttime"] ?? "",
            router: router)
        do {
            let (data, http) = try await rawRequestFull(
                method: "GET", url: url, headers: headers,
                body: nil)
            let json = Self.parseJSON(data)
            noteAuthProbe(
                "play \(label) http=\(http) status="
                + "\(json.map { Self.num($0, "status") } ?? -1)"
                + " code="
                + "\(json.map { Self.num($0, "error_code") } ?? -1)"
                + " len=\(data.count) keys="
                + (json.map { Self.probeKeys($0) } ?? "-"))
            guard (200..<300).contains(http) else { return nil }
            return json
        } catch {
            noteAuthProbe("play \(label) fail net")
            return nil
        }
    }

    /// v153：单程服务端拒绝分类。此前各程只回候选、
    /// error_code/文案全丢，全灭只能盲报「会员/版权/
    /// 下架」。真值表（码优先于文案，同标准版口径）：
    /// | 码/文案 | kind |
    /// | 20010/20017/20018/20028 | auth（死 token/
    ///   需验证，标准版实证码表） |
    /// | 文案含 会员/付费/vip | vip |
    /// | 文案含 版权/下架/不存在/地区 | copyright |
    /// | 文案含 登录 | login |
    /// | status≠1 或 error_code≠0（无文案命中） |
    ///   other（带原始码进探针/文案） |
    /// | status=1 且无码 | nil（无址另算，不冒充拒绝） |
    struct RouteRefusal {
        let code: Int
        let kind: String
    }

    static func refusal(
        in json: [String: Any]
    ) -> RouteRefusal? {
        let data = obj(json, "data")
        let code = [num(json, "error_code"), num(json, "errcode"),
                    num(data, "error_code"), num(data, "errcode")]
            .first { $0 != 0 } ?? 0
        if [20010, 20017, 20018, 20028].contains(code) {
            return RouteRefusal(code: code, kind: "auth")
        }
        let message = firstText(json, [
            "error_msg", "errmsg", "msg", "message", "error",
        ]) + firstText(data, [
            "error_msg", "errmsg", "msg", "message", "error",
        ])
        let lower = message.lowercased()
        if message.contains("会员") || message.contains("付费")
            || lower.contains("vip") {
            return RouteRefusal(code: code, kind: "vip")
        }
        if message.contains("版权") || message.contains("下架")
            || message.contains("不存在")
            || message.contains("地区") {
            return RouteRefusal(code: code, kind: "copyright")
        }
        if message.contains("登录") {
            return RouteRefusal(code: code, kind: "login")
        }
        if num(json, "status") != 1 || code != 0 {
            return RouteRefusal(code: code, kind: "other")
        }
        return nil
    }

    /// tracker 取址单程（auth 路 /tracker/v5/url、
    /// 旧路 /v5/url），回候选序（空=本程无址）。
    /// v151：不再只取首址——v150 实证取址全绿
    /// （verify/authz/tracker 200 status=1 url=1）
    /// 但播放器播不出，单址无退路。url/backupUrl
    /// 全候选收齐，selectSource 逐条预检、播放器
    /// 失败再按序换候选。hash_token 不拼参：上游
    /// 与安卓口径均直用 url 自带签名（key= 查询串），
    /// hash_token 是校验字段非播放参数（假设，探针
    /// keys 已记其存在，真机 pre/playerfail 定音）。
    /// v150 对上游 MakcRe/KuGouMusicApi（MIT，
    /// 795b67b）song_url.js / song_url_auth.js 逐项
    /// 核对：appid 3116、pid 411、page_id 967177915、
    /// ppage_id 356753938,823673182,967485191、
    /// clientver v5=11430/auth=11561、key=MD5(hash+
    /// lite 盐 185672…+3116+mid+userid) 均与此前
    /// 一致；两处此前抄错——①上游模块写 notSign
    /// 但 request.js 只认 notSignature，该字段被
    /// 忽略，上游实际带安卓 signature 发请求，此前
    /// 无签名是抄意图不是抄行为，现补签名（覆盖
    /// 全部参数含 key，body 空）；②auth 路上游无
    /// x-router 且无 IsFreePart，此前带
    /// trackercdn 路由，网关按路由分发可能 404，
    /// 现 auth 首程无路由、失败带路由重试（调用方
    /// 编排），IsFreePart 只留 v5 路。
    private func trackerURL(
        song: Song, session: MusicSession?,
        quality: String, auth: String?, openTime: String?,
        router: String?, routeLabel: String,
        identity: (dfid: String, mid: String, guid: String),
        dfid: String
    ) async -> (candidates: [PlayCandidate],
                refusal: RouteRefusal?) {
        let userid = session?.accountID ?? "0"
        let hash = song.id.lowercased()
        let key = Self.md5Hex(
            hash + Self.signKeySalt + String(Self.appID)
            + identity.mid + userid)
        var extra: [String: String] = [
            "hash": hash,
            "album_id": song.kugouAlbumID ?? "0",
            "album_audio_id": song.kugouAlbumAudioID ?? "0",
            "quality": quality, "area_code": "1",
            "behavior": "play", "cmd": "26", "pid": "411",
            "pidversion": "3001", "version": "11430",
            "page_id": "967177915",
            "ppage_id": "356753938,823673182,967485191",
            "ssa_flag": "is_fromtrack",
            "cdnBackup": "1", "module": "", "key": key,
        ]
        let path: String
        let clientVer: String
        if let auth, let openTime {
            path = "/tracker/v5/url"
            clientVer = "11561"
            extra["need_ogg"] = "1"
            extra["open_time"] = openTime
            extra["auth"] = auth
            extra["ptype"] = "0"
            extra["mtype"] = "0"
            extra["need_m"] = "0"
            extra["module_id"] = "51"
        } else {
            path = "/v5/url"
            clientVer = "11430"
            extra["IsFreePart"] = "0"
        }
        var query = Self.defaultParams(
            dfid: dfid, mid: identity.mid,
            clientVer: clientVer,
            token: session?.kugouToken ?? "",
            userid: session?.accountID ?? "")
        for (name, value) in extra { query[name] = value }
        query["signature"] = Self.signature(query, body: "")
        guard let url = Self.makeURL(
            Self.gatewayBase + path,
            query: query.keys.sorted()
                .map { ($0, query[$0] ?? "") })
        else {
            noteAuthProbe(
                "play route=\(routeLabel) q=\(quality)"
                + " fail badurl")
            return ([], nil)
        }
        let headers = Self.headers(
            dfid: dfid, mid: identity.mid,
            userAgent: Self.androidUA,
            clienttime: query["clienttime"] ?? "",
            router: router)
        do {
            let (data, http) = try await rawRequestFull(
                method: "GET", url: url, headers: headers,
                body: nil)
            let json = Self.parseJSON(data)
            let candidates = json.map {
                Self.pickPlayCandidates($0, songDuration: song.duration)
            } ?? []
            let refusal = candidates.isEmpty
                ? json.flatMap { Self.refusal(in: $0) } : nil
            noteAuthProbe(
                "play route=\(routeLabel) q=\(quality)"
                + " http=\(http) status="
                + "\(json.map { Self.num($0, "status") } ?? -1)"
                + " code="
                + "\(json.map { Self.num($0, "error_code") } ?? -1)"
                + " len=\(data.count) keys="
                + (json.map { Self.probeKeys($0) } ?? "-")
                + " url=\(candidates.count)"
                + " ext=\(candidates.first?.format ?? "-")"
                + " orig=\(candidates.first?.origScheme ?? "-")"
                + " trial=\(candidates.first?.trial == true ? 1 : 0)"
                + (refusal.map {
                    " ref=\($0.kind):\($0.code)" } ?? ""))
            guard (200..<300).contains(http) else {
                return ([], refusal)
            }
            return (candidates, refusal)
        } catch {
            noteAuthProbe(
                "play route=\(routeLabel) q=\(quality) fail net")
            return ([], nil)
        }
    }

    /// 标准版口径老路兜底（概念身份全灭时）：
    /// 移动 getSongInfo（key=MD5(hash+kgcloud)，
    /// 登录 vip=1/游客 65530）与 Web getdata
    /// （appid 1014/platid 4）拆成两程独立返回。
    /// v152：此前 legacyURL 在 mobile 有候选时直接
    /// 返回，mobile 候选预检全拒（TLS 死 host 等）
    /// 时 web 程根本轮不到——一程失败收尾的病。
    /// 现编排层逐程 selectSource，拒了落下一程。
    /// v151 实证 mobile 路 sharefs host 预检 ok
    /// 出声，legacy 优先级提前到音质降档之前
    /// （编排真值表见 resolvePlayURL），不删程。
    private func legacyMobile(
        song: Song, session: MusicSession?
    ) async -> (candidates: [PlayCandidate],
                refusal: RouteRefusal?) {
        let hash = song.id.lowercased()
        let loggedIn = !(session?.kugouToken ?? "").isEmpty
        var mobileQuery: [(String, String)] = [
            ("cmd", "playInfo"), ("hash", hash),
            ("key", Self.md5Hex(hash + "kgcloud")),
            ("album_id", song.kugouAlbumID ?? "0"),
            ("pid", "1"), ("forceDown", "0"),
            ("vip", loggedIn ? "1" : "65530"),
        ]
        if let userid = session?.accountID, !userid.isEmpty {
            mobileQuery.append(("userid", userid))
        }
        if let token = session?.kugouToken, !token.isEmpty {
            mobileQuery.append(("token", token))
        }
        guard let url = Self.makeURL(
            "https://m.kugou.com/app/i/getSongInfo.php",
            query: mobileQuery) else {
            noteAuthProbe("play route=mobile fail badurl")
            return ([], nil)
        }
        return await legacyStep(
            label: "mobile", url: url,
            headers: [
                "User-Agent": Self.androidUA,
                "Referer": "https://m.kugou.com/",
            ], songDuration: song.duration)
    }

    private func legacyWeb(
        song: Song, session: MusicSession?,
        identity: (dfid: String, mid: String, guid: String),
        dfid: String
    ) async -> (candidates: [PlayCandidate],
                refusal: RouteRefusal?) {
        let hash = song.id.lowercased()
        var webQuery: [(String, String)] = [
            ("r", "play/getdata"), ("hash", hash),
            ("album_id", song.kugouAlbumID ?? "0"),
        ]
        if let albumAudioID = song.kugouAlbumAudioID,
           !albumAudioID.isEmpty {
            webQuery.append(("album_audio_id", albumAudioID))
        }
        webQuery.append(contentsOf: [
            ("appid", "1014"), ("platid", "4"),
            ("mid", identity.mid), ("dfid", dfid),
            ("userid", session?.accountID ?? "0"),
            ("token", session?.kugouToken ?? ""),
        ])
        guard let url = Self.makeURL(
            "https://wwwapi.kugou.com/yy/index.php",
            query: webQuery) else {
            noteAuthProbe("play route=web fail badurl")
            return ([], nil)
        }
        return await legacyStep(
            label: "web", url: url,
            headers: ["User-Agent": Self.androidUA],
            songDuration: song.duration)
    }

    private func legacyStep(
        label: String, url: URL, headers: [String: String],
        songDuration: Double
    ) async -> (candidates: [PlayCandidate],
                refusal: RouteRefusal?) {
        do {
            let (data, http) = try await rawRequestFull(
                method: "GET", url: url, headers: headers,
                body: nil)
            let json = Self.parseJSON(data)
            var candidates: [PlayCandidate] = []
            if let json, Self.num(json, "status") == 1 {
                candidates = Self.pickPlayCandidates(
                    json, songDuration: songDuration)
            }
            let refusal = candidates.isEmpty
                ? json.flatMap { Self.refusal(in: $0) } : nil
            noteAuthProbe(
                "play route=\(label) http=\(http) status="
                + "\(json.map { Self.num($0, "status") } ?? -1)"
                + " code="
                + "\(json.map { Self.num($0, "error_code") } ?? -1)"
                + " len=\(data.count) keys="
                + (json.map { Self.probeKeys($0) } ?? "-")
                + " url=\(candidates.count)"
                + " ext=\(candidates.first?.format ?? "-")"
                + " orig=\(candidates.first?.origScheme ?? "-")"
                + " trial=\(candidates.first?.trial == true ? 1 : 0)"
                + (refusal.map {
                    " ref=\($0.kind):\($0.code)" } ?? ""))
            guard (200..<300).contains(http) else {
                return ([], refusal)
            }
            return (candidates, refusal)
        } catch {
            noteAuthProbe("play route=\(label) fail net")
            return ([], nil)
        }
    }

    /// v151 播放候选：一条可试播的地址 + 格式 +
    /// 原始 scheme。url 已升 https（ATS 只放行
    /// login 域，http 直给 AVPlayer 必被挡；升后
    /// 是否真通靠预检逐条验，backup 换 host 兜底）。
    struct PlayCandidate {
        let url: URL
        let format: String
        let origScheme: String
        let origin: String
        /// v152：试听片段标记（is_free_part 或响应
        /// 时长远短于歌曲时长）。试听不抢首位：
        /// selectSource 只记 fallback 继续找整曲，
        /// 全程无整曲才放行试听（口径不变）。
        let trial: Bool
    }

    /// 候选收集真值表：
    /// | 响应形状 | 候选序 |
    /// | url:[a,b] backupUrl:[c] | a,b,c（主址优先，
    ///   backup 不抢首位、作预检/播放失败退路） |
    /// | 顶层无址 data.url 有 | data 候选 |
    /// | extName=mp3 且 url 无扩展名 | format=mp3 |
    /// | extName=ogg（auth 路 need_ogg=1 可能） |
    ///   format=ogg 排最后，预检定性拒绝后落 v5 路 |
    /// | url 含空格/中文未编码 | 百分号编码后收 |
    /// | 重复地址 | 去重保序 |
    private static func pickPlayCandidates(
        _ json: [String: Any], songDuration: Double = 0
    ) -> [PlayCandidate] {
        // 试听真值表：
        // | is_free_part/free_part=1 | trial |
        // | 响应时长>0 且 < 歌曲时长 60%
        //   （歌曲>60s，时长 ms 自动换算） | trial |
        // | 其余/字段缺失 | 整曲（不误标） |
        let dataForTrial = obj(json, "data")
        var trial = num(json, "is_free_part") == 1
            || num(dataForTrial, "is_free_part") == 1
            || num(json, "free_part") == 1
            || num(dataForTrial, "free_part") == 1
        if !trial, songDuration > 60 {
            var respDuration = Double(max(
                num(json, "timelength"), num(json, "timelen"),
                num(dataForTrial, "timelength"),
                num(dataForTrial, "timelen")))
            if respDuration > 10000 { respDuration /= 1000 }
            if respDuration > 0,
               respDuration < songDuration * 0.6 {
                trial = true
            }
        }
        let data = obj(json, "data")
        var extName = firstText(
            json, ["extName", "extname", "ext_name"])
            .lowercased()
            .trimmingCharacters(
                in: CharacterSet(charactersIn: ". "))
        if extName.isEmpty {
            extName = firstText(
                data, ["extName", "extname", "ext_name"])
                .lowercased()
                .trimmingCharacters(
                    in: CharacterSet(charactersIn: ". "))
        }
        if extName.isEmpty {
            let fileName = firstText(
                json, ["fileName", "filename", "FileName"])
            if let dot = fileName.lastIndex(of: ".") {
                extName = fileName[
                    fileName.index(after: dot)...]
                    .lowercased()
            }
        }
        var raw: [(String, String)] = []
        func collect(_ dict: [String: Any], _ prefix: String) {
            for key in ["url", "play_url", "playUrl",
                        "backupUrl", "backup_url",
                        "play_backup_url"] {
                if let array = dict[key] as? [Any] {
                    for element in array {
                        if let text = element as? String,
                           text.hasPrefix("http") {
                            raw.append((text, prefix + key))
                        }
                    }
                } else {
                    let value = str(dict, key)
                    if value.hasPrefix("http") {
                        raw.append((value, prefix + key))
                    }
                }
            }
        }
        collect(json, "")
        if raw.isEmpty { collect(data, "data.") }
        var seen = Set<String>()
        var candidates: [PlayCandidate] = []
        for (text, origin) in raw {
            let cleaned = text
                .replacingOccurrences(of: "\\/", with: "/")
                .trimmingCharacters(in: .whitespaces)
            guard seen.insert(cleaned).inserted else {
                continue
            }
            var url = URL(string: cleaned)
            if url == nil {
                url = cleaned.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed)
                    .flatMap { URL(string: $0) }
            }
            guard let parsed = url,
                  let upgraded = Song.normalizedCoverURL(
                    parsed) else { continue }
            let pathExt = parsed.pathExtension.lowercased()
            candidates.append(PlayCandidate(
                url: upgraded,
                format: pathExt.isEmpty ? extName : pathExt,
                origScheme: parsed.scheme?.lowercased()
                    ?? "-",
                origin: origin, trial: trial))
        }
        // AVPlayer 可播格式优先（稳定序）：mp3/m4a/
        // aac/flac/wav/mp4 在前，未知居中，ogg/opus/
        // ape/wma（AVPlayer 不支持、安卓 ExoPlayer
        // 支持——两版口径差在此）垫底。
        func rank(_ format: String) -> Int {
            switch format {
            case "mp3", "m4a", "aac", "flac", "wav",
                 "mp4", "alac", "aiff":
                return 0
            case "ogg", "opus", "ape", "wma":
                return 2
            default:
                return 1
            }
        }
        let ranked = candidates.enumerated().sorted {
            let ra = rank($0.element.format)
            let rb = rank($1.element.format)
            return ra == rb
                ? $0.offset < $1.offset : ra < rb
        }.map { $0.element }
        // v152 host 多样化：同格式档内不同 host 先
        // 各出一条再排同 host 的其余条。v151 实证
        // fs.youthandroid TLS err=-1200 全死、换
        // sharefs host 即通；若前几条全是同一死
        // host，预检名额被白烧、backup host 轮不到。
        // 多样化只在同格式档内做，ogg 档不许靠
        // 独有 host 跳到 mp3 档前面占预检名额。
        var diversified: [PlayCandidate] = []
        for rankValue in 0...2 {
            let group = ranked.filter {
                rank($0.format) == rankValue
            }
            var seenHosts = Set<String>()
            var firstOfHost: [PlayCandidate] = []
            var restOfHost: [PlayCandidate] = []
            for candidate in group {
                let host = candidate.url.host ?? "-"
                if seenHosts.insert(host).inserted {
                    firstOfHost.append(candidate)
                } else {
                    restOfHost.append(candidate)
                }
            }
            diversified += firstOfHost + restOfHost
        }
        return diversified
    }

    private enum PrecheckVerdict {
        case accept
        case definitiveReject
        case inconclusive
    }

    /// 候选预检：Range 首 2KB + 播放同款头，只读
    /// 首 64 字节判魔数，随即断开（不整文件下载）。
    /// 真值表（先表后码）：
    /// | 状态 | 魔数/Content-Type | 判定 |
    /// | 200/206 | ID3/帧同步/fLaC/ftyp/RIFF/ADTS | 收 |
    /// | 200/206 | 未知魔数 + audio/* 或 octet | 收 |
    /// | 200/206 | OggS 或 ext=ogg/opus | 定性拒
    ///   （AVPlayer 不支持，落下一路） |
    /// | 200/206 | </{ 开头（错误页） | 定性拒 |
    /// | 401/403/404/410 | 任意 | 定性拒（换候选） |
    /// | 408/416/429/5xx | 任意 | 不确定（留兜底） |
    /// | ATS(-1022)/TLS/DNS/连不上 | — | 定性拒
    ///   （https 升后此 host 对播放器同样死） |
    /// | 超时/断网 | — | 不确定（留兜底） |
    /// 探针只记 host/ext/http/ct/magic/判定，
    /// 不记完整 URL/查询串/凭证。
    /// v152：回 (判定, host 是否定性死)。TLS/ATS/
    /// DNS 类错误是 host 级的，同 host 其余候选
    /// 不必再逐条烧预检（err=-1200 类），
    /// selectSource 直接跳过并记 verdict=hostdead。
    /// v154 超时缩短：原候选 8→5 秒、换域 https
    /// 4 秒、换域 http 3 秒（调用方传 timeout）。
    /// 死 host 多为 TLS/DNS 快速定性拒，真正拖
    /// 长的是挂起型 host；缩短只把「等满」提前
    /// 转不确定，判定口径不变——超时恒为不确定
    /// 不是定性拒，正常 host 慢响应仍留 fallback
    /// 兜底、播放器再以自身加载超时定音，不误杀。
    /// probeTag 为换域标记（swap=原host scheme=），
    /// 只记 host/scheme，不记路径/查询串/凭证。
    private func precheck(
        _ candidate: PlayCandidate, route: String,
        timeout: TimeInterval = 5, probeTag: String = ""
    ) async -> (verdict: PrecheckVerdict, hostDead: Bool) {
        if candidate.format == "ogg"
            || candidate.format == "opus" {
            noteAuthProbe(
                "play pre route=\(route)"
                + " host=\(Self.probeHost(candidate.url))"
                + " ext=\(candidate.format) verdict=fmt")
            return (.definitiveReject, false)
        }
        var request = URLRequest(url: candidate.url)
        request.timeoutInterval = timeout
        request.setValue(
            "bytes=0-2047", forHTTPHeaderField: "Range")
        for (key, value) in Self.playbackHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (bytes, response) = try await URLSession
                .shared.bytes(for: request)
            let http = (response as? HTTPURLResponse)?
                .statusCode ?? -1
            let contentType = ((response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Content-Type")
                ?? "-")
                .split(separator: ";").first
                .map(String.init) ?? "-"
            var head: [UInt8] = []
            for try await byte in bytes {
                head.append(byte)
                if head.count >= 64 { break }
            }
            let magic = Self.magicLabel(head)
            let verdict: PrecheckVerdict
            if http == 200 || http == 206 {
                if magic == "ogg" || magic == "html"
                    || magic == "json" || magic == "empty" {
                    verdict = .definitiveReject
                } else if magic != "unknown"
                    || contentType.hasPrefix("audio/")
                    || contentType
                        == "application/octet-stream" {
                    verdict = .accept
                } else {
                    verdict = .inconclusive
                }
            } else if [401, 403, 404, 410].contains(http) {
                verdict = .definitiveReject
            } else {
                verdict = .inconclusive
            }
            noteAuthProbe(
                "play pre route=\(route)"
                + " host=\(Self.probeHost(candidate.url))"
                + " ext=\(candidate.format) http=\(http)"
                + " ct=\(contentType) magic=\(magic)"
                + " orig=\(candidate.origScheme)"
                + probeTag
                + " verdict=\(Self.verdictLabel(verdict))")
            return (verdict, false)
        } catch {
            if Task.isCancelled {
                return (.inconclusive, false)
            }
            let code = (error as? URLError)?.code.rawValue
                ?? (error as NSError).code
            let definitive: Set<Int> = [
                -1022, -1003, -1004,
                -1200, -1201, -1202, -1203, -1204,
                -1205, -1206,
            ]
            let hostDead = definitive.contains(code)
            let verdict: PrecheckVerdict = hostDead
                ? .definitiveReject : .inconclusive
            noteAuthProbe(
                "play pre route=\(route)"
                + " host=\(Self.probeHost(candidate.url))"
                + " ext=\(candidate.format) err=\(code)"
                + " orig=\(candidate.origScheme)"
                + probeTag
                + " verdict=\(Self.verdictLabel(verdict))")
            return (verdict, hostDead)
        }
    }

    private static func verdictLabel(
        _ verdict: PrecheckVerdict
    ) -> String {
        switch verdict {
        case .accept: return "ok"
        case .definitiveReject: return "no"
        case .inconclusive: return "maybe"
        }
    }

    private static func probeHost(_ url: URL) -> String {
        String((url.host ?? "-").prefix(40))
    }

    /// v154 换域目标 host：只放代码/真机已实证
    /// 的文件 CDN host。sharefs 系 v151 mobile 路
    /// 预检 ok 出声、v152 笔记定版勿回退；其余
    /// 代码里的 kugou.com 域名（gateway/trackercdn
    /// 等）是 API/路由域、不是文件 CDN，同路径
    /// 换过去无意义，不臆造未实证 host 凑数。
    /// 假设待真机定音：①sharefs 全域名为
    /// sharefs.kugou.com（既有注释只记 sharefs）；
    /// ②tracker 候选路径/签名查询串换到 sharefs
    /// 同路径仍有效（签名不绑 host）。探针
    /// swap=原host host=sharefs.kugou.com 的
    /// verdict/err/http 直接证实或证伪。
    private static let swapHosts = ["sharefs.kugou.com"]

    /// 同路径换域：只换 scheme/host，去端口与
    /// userinfo，path/query/fragment 原样保留
    /// （URLComponents 不重编码既有百分号编码，
    /// 签名查询串逐字不变）。构造失败回 nil，
    /// 调用方跳过该变体、不堵原候选路径。
    private static func hostSwappedURL(
        _ url: URL, host: String, scheme: String
    ) -> URL? {
        guard var components = URLComponents(
            url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = scheme
        components.host = host
        components.port = nil
        components.user = nil
        components.password = nil
        return components.url
    }

    private func swapRejectCached(_ url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return swapRejectCache.contains(url.absoluteString)
    }

    private func cacheSwapReject(_ url: URL) {
        lock.lock()
        if swapRejectCache.count > 128 {
            swapRejectCache.removeAll()
        }
        swapRejectCache.insert(url.absoluteString)
        lock.unlock()
    }

    private static func magicLabel(
        _ head: [UInt8]
    ) -> String {
        if head.isEmpty { return "empty" }
        func hasPrefix(_ bytes: [UInt8]) -> Bool {
            head.count >= bytes.count
                && Array(head.prefix(bytes.count)) == bytes
        }
        if hasPrefix([0x49, 0x44, 0x33]) { return "id3" }
        if hasPrefix([0x66, 0x4C, 0x61, 0x43]) {
            return "flac"
        }
        if hasPrefix([0x4F, 0x67, 0x67, 0x53]) {
            return "ogg"
        }
        if hasPrefix([0x52, 0x49, 0x46, 0x46]) {
            return "riff"
        }
        if head.count >= 8,
           Array(head[4..<8]) == [0x66, 0x74, 0x79, 0x70] {
            return "ftyp"
        }
        if head.count >= 2, head[0] == 0xFF,
           head[1] & 0xE0 == 0xE0 {
            return "mp3frame"
        }
        let first = head.first {
            $0 != 0x20 && $0 != 0x0A && $0 != 0x0D
                && $0 != 0x09
        }
        if first == 0x3C { return "html" }
        if first == 0x7B { return "json" }
        return "unknown"
    }

    /// 候选选择：逐条预检（至多 6 条，v152 由 4
    /// 放宽——backup 换 host 候选常排在后面），
    /// 首个整曲收的作源、其余非定性拒/非不可播
    /// 格式/非死 host 的按序入 stash 供播放器
    /// 失败重试；全定性拒回 nil 落下一程；只有
    /// 不确定/试听时回 fallback（调用方继续试
    /// 下一程，全程无整曲才用它）。同 host 定性
    /// 死（TLS -1200 类）后同 host 候选直接跳过
    /// 记 verdict=hostdead，不烧预检名额。
    /// v154 换域重试（v153 真机「我走后·小米」：
    /// cand=16 全程有候选、fs.youthandroid
    /// err=-1200 TLS 死，mobile/web 本首零候选，
    /// 全灭报 CDN）：原候选无整曲收时，同路径+
    /// 同签名查询串换 swapHosts 逐个预检。名额 6
    /// + host 多样化 + 死 host 跳过口径不变，换域
    /// 是名额之外的独立阶段、至多 2 条 https。
    /// 换域种子真值表（swapEligible + 收集条件）：
    /// | trial | 不可播格式 | host 已是换域目标
    ///   | 预检结果 | 作种子 |
    /// | 是 | * | * | * | 否（试听不抢整曲程） |
    /// | 否 | 是 | * | * | 否（格式病换域无用） |
    /// | 否 | 否 | 是 | * | 否（换到自己无意义） |
    /// | 否 | 否 | 否 | 整曲收 | 否（已回源） |
    /// | 否 | 否 | 否 | 定性拒/hostdead/不确定
    ///   | 是 |
    /// 换域判定真值表：
    /// | https 换域 | http 同 host 双试 | 处理 |
    /// | 收 | 不试 | 立即回源，chain 记 swapok |
    /// | 不确定 | 不试 | 记 swapFallback+stash，
    ///   chain 记 swapmaybe，不堵下一程 |
    /// | 定性拒 | 试（3 秒） | 见下行 |
    /// | 定性拒 | 收 | 回源 chain 记 swaphttpok
    ///   （预检实证通才收，播放器失败仍有候选
    ///   重试+跨平台救援兜底） |
    /// | 定性拒 | err=-1022 | ATS 挡（Info.plist
    ///   只放行 login 域），探针 scheme=http
    ///   err=-1022 定音；不作源/fallback/stash，
    ///   不标 host 死（是 scheme 问题非 host 病） |
    /// | 定性拒 | 其余拒/不确定 | 同上不作兜底，
    ///   http 源播放器大概率 ATS 挡，拿它当
    ///   fallback 只会堵住救援 |
    /// fallback 优先级：原候选不确定整曲 >
    /// https 换域不确定整曲 > 试听收（口径不变）。
    /// swap 回值 -/ok/httpok/maybe/no 进程链
    /// 后缀，探针链 480 字截断也留得住结论。
    private func selectSource(
        _ candidates: [PlayCandidate], song: Song,
        quality: AudioQuality, route: String
    ) async -> (accepted: AudioSource?,
                fallback: AudioSource?,
                stash: [AudioSource],
                swap: String) {
        guard !candidates.isEmpty else {
            return (nil, nil, [], "-")
        }
        func source(_ candidate: PlayCandidate) -> AudioSource {
            AudioSource(
                url: candidate.url, md5: nil,
                format: candidate.format.isEmpty
                    ? nil : candidate.format,
                quality: quality, isDolby: false,
                isFromCache: false, cacheKey: nil)
        }
        func playableRest(
            excluding chosen: PlayCandidate,
            rejected: Set<URL>, deadHosts: Set<String>
        ) -> [AudioSource] {
            candidates.filter {
                $0.url != chosen.url
                    && !rejected.contains($0.url)
                    && !deadHosts.contains($0.url.host ?? "-")
                    && !["ogg", "opus", "ape", "wma"]
                        .contains($0.format)
            }.map(source)
        }
        func deduped(
            _ sources: [AudioSource]
        ) -> [AudioSource] {
            var seen = Set<URL>()
            return sources.filter {
                seen.insert($0.url).inserted
            }
        }
        func swapEligible(
            _ candidate: PlayCandidate
        ) -> Bool {
            !candidate.trial
                && !["ogg", "opus", "ape", "wma"]
                    .contains(candidate.format)
                && !KugouLiteClient.swapHosts.contains(
                    candidate.url.host ?? "-")
        }
        var fallback: PlayCandidate?
        var trialFallback: PlayCandidate?
        var rejected = Set<URL>()
        var deadHosts = Set<String>()
        var swapSeeds: [PlayCandidate] = []
        for candidate in candidates.prefix(6) {
            if Task.isCancelled { break }
            let host = candidate.url.host ?? "-"
            if deadHosts.contains(host) {
                rejected.insert(candidate.url)
                noteAuthProbe(
                    "play pre route=\(route) host=\(host)"
                    + " ext=\(candidate.format)"
                    + " verdict=hostdead")
                if swapEligible(candidate) {
                    swapSeeds.append(candidate)
                }
                continue
            }
            let result = await precheck(candidate, route: route)
            switch result.verdict {
            case .accept:
                if candidate.trial {
                    // 试听不抢首位，记 fallback 继续
                    // 找整曲（同程其余候选/下一程）。
                    if trialFallback == nil {
                        trialFallback = candidate
                    }
                    continue
                }
                return (source(candidate), nil,
                        [source(candidate)] + playableRest(
                            excluding: candidate,
                            rejected: rejected,
                            deadHosts: deadHosts), "-")
            case .definitiveReject:
                rejected.insert(candidate.url)
                if result.hostDead { deadHosts.insert(host) }
                if swapEligible(candidate) {
                    swapSeeds.append(candidate)
                }
            case .inconclusive:
                if fallback == nil, !candidate.trial {
                    fallback = candidate
                } else if trialFallback == nil,
                          candidate.trial {
                    trialFallback = candidate
                }
                if swapEligible(candidate) {
                    swapSeeds.append(candidate)
                }
            }
        }
        // v154 换域阶段：种子按原候选序（已含
        // host 多样化序），每种子逐个换域 host，
        // https 实预检至多 2 条；同换域 URL 去重，
        // 定性拒缓存命中只记 swapcached 不重预检。
        var swapOutcome = "-"
        var swapFallback: PlayCandidate?
        var swapStash: [AudioSource] = []
        var attemptedSwapURLs = Set<String>()
        var httpsAttempts = 0
        seedLoop: for seed in swapSeeds {
            if Task.isCancelled { break }
            let seedHost = seed.url.host ?? "-"
            for swapHost in Self.swapHosts {
                if httpsAttempts >= 2 { break seedLoop }
                guard let httpsURL = Self.hostSwappedURL(
                        seed.url, host: swapHost,
                        scheme: "https"),
                      attemptedSwapURLs.insert(
                        httpsURL.absoluteString).inserted
                else { continue }
                let httpsCandidate = PlayCandidate(
                    url: httpsURL, format: seed.format,
                    origScheme: seed.origScheme,
                    origin: seed.origin + "+swap",
                    trial: false)
                if swapRejectCached(httpsURL) {
                    if swapOutcome == "-" {
                        swapOutcome = "no"
                    }
                    noteAuthProbe(
                        "play pre route=\(route)"
                        + " host=\(swapHost)"
                        + " ext=\(seed.format)"
                        + " swap=\(seedHost)"
                        + " scheme=https"
                        + " verdict=swapcached")
                    continue
                }
                httpsAttempts += 1
                let httpsResult = await precheck(
                    httpsCandidate, route: route,
                    timeout: 4,
                    probeTag: " swap=\(seedHost)"
                        + " scheme=https")
                switch httpsResult.verdict {
                case .accept:
                    return (source(httpsCandidate), nil,
                            deduped(
                                [source(httpsCandidate)]
                                + playableRest(
                                    excluding: seed,
                                    rejected: rejected,
                                    deadHosts: deadHosts)
                                + swapStash), "ok")
                case .inconclusive:
                    if swapFallback == nil {
                        swapFallback = httpsCandidate
                    }
                    swapStash.append(
                        source(httpsCandidate))
                    swapOutcome = "maybe"
                case .definitiveReject:
                    cacheSwapReject(httpsURL)
                    if swapOutcome == "-" {
                        swapOutcome = "no"
                    }
                    // http 双试：https 定性拒才试，
                    // 探针 scheme=http + err/http
                    // 区分 ATS 挡与 host/路径真拒。
                    guard let httpURL =
                            Self.hostSwappedURL(
                                seed.url, host: swapHost,
                                scheme: "http"),
                          attemptedSwapURLs.insert(
                            httpURL.absoluteString)
                            .inserted
                    else { continue }
                    if swapRejectCached(httpURL) {
                        noteAuthProbe(
                            "play pre route=\(route)"
                            + " host=\(swapHost)"
                            + " ext=\(seed.format)"
                            + " swap=\(seedHost)"
                            + " scheme=http"
                            + " verdict=swapcached")
                        continue
                    }
                    let httpCandidate = PlayCandidate(
                        url: httpURL, format: seed.format,
                        origScheme: seed.origScheme,
                        origin: seed.origin + "+swaphttp",
                        trial: false)
                    let httpResult = await precheck(
                        httpCandidate, route: route,
                        timeout: 3,
                        probeTag: " swap=\(seedHost)"
                            + " scheme=http")
                    if httpResult.verdict == .accept {
                        return (source(httpCandidate), nil,
                                deduped(
                                    [source(httpCandidate)]
                                    + playableRest(
                                        excluding: seed,
                                        rejected: rejected,
                                        deadHosts:
                                            deadHosts)
                                    + swapStash),
                                "httpok")
                    }
                    if httpResult.verdict
                        == .definitiveReject {
                        cacheSwapReject(httpURL)
                    }
                }
                if Task.isCancelled { break seedLoop }
            }
        }
        let chosen = fallback ?? swapFallback
            ?? trialFallback
        if let chosen {
            return (nil, source(chosen),
                    deduped(
                        [source(chosen)] + playableRest(
                            excluding: chosen,
                            rejected: rejected,
                            deadHosts: deadHosts)
                        + swapStash), swapOutcome)
        }
        return (nil, nil, [], swapOutcome)
    }

    /// v152 字段回填：收藏/存量条目 album_id 或
    /// album_audio_id 缺失（nil/"0"）时，按歌名+
    /// 歌手搜索同 hash 条目补齐再取址（安卓
    /// extId 在收藏/搜索时即带两 id，iOS 存量
    /// 条目可能没有）。搜不到/失败不堵取址，
    /// 原样带 "0" 继续全程。探针记 hit/miss。
    private func backfilledSong(_ song: Song) async -> Song {
        let albumMissing = (song.kugouAlbumID ?? "0") == "0"
            || (song.kugouAlbumID ?? "").isEmpty
        let audioMissing = (song.kugouAlbumAudioID ?? "0") == "0"
            || (song.kugouAlbumAudioID ?? "").isEmpty
        guard albumMissing || audioMissing else { return song }
        do {
            let (items, _) = try await searchRawItems(
                keyword: "\(song.title) \(song.artist)",
                page: 1)
            let pairs = items.compactMap { item in
                Self.parseSong(item).map { ($0, item) }
            }
            guard let (hit, hitRaw) = pairs.first(
                where: { $0.0.id == song.id }) else {
                noteAuthProbe(
                    "play backfill miss"
                    + " album=\(albumMissing ? 0 : 1)"
                    + " audio=\(audioMissing ? 0 : 1)")
                return song
            }
            var filled = song
            if albumMissing { filled.kugouAlbumID = hit.kugouAlbumID }
            if audioMissing {
                filled.kugouAlbumAudioID = hit.kugouAlbumAudioID
            }
            noteAuthProbe(
                "play backfill hit"
                + " album=\(filled.kugouAlbumID == nil ? 0 : 1)"
                + " audio="
                + "\(filled.kugouAlbumAudioID == nil ? 0 : 1)"
                + " priv="
                + "\(Self.rawPrivilege(hitRaw).map(String.init) ?? "-")")
            return filled
        } catch {
            noteAuthProbe("play backfill fail net")
            return song
        }
    }

    /// v153 严格匹配归一：去音频后缀、小写、只留
    /// 字母数字（空格/标点/全半角差异不挡同曲判定，
    /// 歌名歌手本体不同仍对不上，不串版本）。
    private static func strictKey(_ text: String) -> String {
        strippedAudioExtension(text).lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map { String(Character($0)) }.joined()
    }

    /// v153 换 hash 救援：全程零候选（服务端对原
    /// hash 全拒）时，收藏行 hash 可能已失效/是
    /// 其他音质档 hash，回填只认同 hash 救不了。
    /// 按歌名+歌手搜索，严格同名同歌手（歌手可
    /// 互含，如合唱署名差异）且 hash 不同、或同
    /// hash 但 id 更全的条目作救援条目；无严格
    /// 命中回 nil，不拿近似曲冒充。探针记
    /// hit/miss/hashchg/priv。
    private func rescueSong(_ song: Song) async -> Song? {
        do {
            let (items, _) = try await searchRawItems(
                keyword: "\(song.title) \(song.artist)",
                page: 1)
            let titleKey = Self.strictKey(song.title)
            let artistKey = Self.strictKey(song.artist)
            guard !titleKey.isEmpty, !artistKey.isEmpty
            else { return nil }
            var best: (song: Song, raw: [String: Any],
                       exactArtist: Bool)?
            for item in items {
                guard let candidate = Self.parseSong(item),
                      Self.strictKey(candidate.title) == titleKey
                else { continue }
                let candArtist = Self.strictKey(candidate.artist)
                let exact = candArtist == artistKey
                guard exact || candArtist.contains(artistKey)
                        || artistKey.contains(candArtist),
                      !candArtist.isEmpty else { continue }
                let hashChanged = candidate.id != song.id
                let idsFuller =
                    (song.kugouAlbumID == nil
                        && candidate.kugouAlbumID != nil)
                    || (song.kugouAlbumAudioID == nil
                        && candidate.kugouAlbumAudioID != nil)
                guard hashChanged || idsFuller else { continue }
                if best == nil
                    || (exact && best?.exactArtist != true) {
                    best = (candidate, item, exact)
                    if exact, hashChanged { break }
                }
            }
            guard let best else {
                noteAuthProbe("play rescue miss")
                return nil
            }
            var rescued = song
            rescued.id = best.song.id
            rescued.kugouAlbumID =
                best.song.kugouAlbumID ?? song.kugouAlbumID
            rescued.kugouAlbumAudioID =
                best.song.kugouAlbumAudioID
                ?? song.kugouAlbumAudioID
            if rescued.duration <= 0 {
                rescued.duration = best.song.duration
            }
            noteAuthProbe(
                "play rescue hit hashchg="
                + "\(best.song.id != song.id ? 1 : 0)"
                + " album=\(rescued.kugouAlbumID == nil ? 0 : 1)"
                + " audio="
                + "\(rescued.kugouAlbumAudioID == nil ? 0 : 1)"
                + " priv="
                + "\(Self.rawPrivilege(best.raw).map(String.init) ?? "-")")
            return rescued
        } catch {
            noteAuthProbe("play rescue fail net")
            return nil
        }
    }

    /// v152 取址编排真值表（候选程序，全程审计）：
    /// | 程 | 触发条件 | 失败后 |
    /// | 回填 | album/audio id 缺失 | 搜同 hash
    ///   补齐，失败带 0 继续 |
    /// | auth 对 | 已登录 | gz 路由→无路由各一次，
    ///   仍空跳过 auth 程（不收尾） |
    /// | auth320 | 有 auth 对 | 无候选/全定性拒→
    ///   带 trackercdn 路由 auth-r 重试一次；
    ///   再拒落 v5 |
    /// | v5-320 | 恒试 | 无候选/全拒→无路由
    ///   v5-r 重试一次；再拒落 legacy |
    /// | mobile | 恒试（legacy 已证成功率，
    ///   提前到降档前） | 无候选/全拒落 web |
    /// | web | 恒试 | 无候选/全拒落降档 |
    /// | auth128/v5-128 | 音质链有 128 且首档
    ///   非 128 | 同上重试口径 |
    /// | 任一程 | 整曲预检收 | 立即回源+stash |
    /// | 任一程 | 无整曲收且有换域种子 | 同路径
    ///   换 sharefs https 预检（定性拒再 http
    ///   双试），收立即回源、不确定记 fallback、
    ///   全拒落下一程（v154，见 selectSource） |
    /// | 任一程 | 只有试听/不确定 | 记 fallback，
    ///   继续下一程找整曲 |
    /// | 全程 | 无整曲有 fallback | 回 fallback
    ///   （试听放行口径不变） |
    /// | 救援 | 全程零候选且无 fallback | 严格同名
    ///   同歌手换 hash/补 id 后 mobile→web→v5-128
    ///   各一程（v153） |
    /// | 全灭 | 无候选/全定性拒 | 探针记程链+拒绝
    ///   分类+vipday 后按真值表分文案抛错（v153，
    ///   见 resolvePlayURL 尾部） |
    /// standard 音质首档即 128，序为 auth128→
    /// v5-128→mobile→web（无重复降档程）。
    /// 取消（切歌）任一程间即抛 CancellationError，
    /// 不把取消拖成全程跑完。auth 对跨音质复用。
    func resolvePlayURL(
        song rawSong: Song, session: MusicSession?,
        quality: AudioQuality
    ) async throws -> AudioSource {
        let qualities: [String]
        switch quality {
        case .standard: qualities = ["128"]
        case .exhigh, .auto, .dolby:
            qualities = ["320", "128"]
        }
        let song = await backfilledSong(rawSong)
        let identity = await deviceIdentity()
        let (dfid, dfidKind) = effectiveDfid(identity)
        let loggedIn = !(session?.kugouToken ?? "").isEmpty
        // v153：播放前确认今日免费 VIP（此前只在
        // 启动/登录页领，启动领取失败或跨天后会员
        // 歌全天失败）。已领日零成本直回，未确认
        // 10 分钟节流重试（claimDailyVIP 内）。
        if loggedIn { await claimDailyVIP() }
        var authPair: (auth: String, openTime: String)?
        if loggedIn {
            let routers: [String?] = [
                "trackercdngz.kugou.com", nil,
            ]
            for router in routers where authPair == nil {
                let suffix = router == nil ? "-r" : ""
                guard let verify = await authStep(
                    label: "verify\(suffix)",
                    path: "/v1/user_verify", router: router,
                    extra: ["module_id": "51"],
                    clientVer: Self.clientVer,
                    session: session, identity: identity,
                    dfid: dfid)
                else { continue }
                let auth0 = Self.firstText(
                    Self.obj(verify, "data"), ["auth"])
                guard !auth0.isEmpty else { continue }
                guard let authorization = await authStep(
                    label: "authz\(suffix)",
                    path: "/v1/authorization", router: router,
                    extra: [
                        "authorization": auth0,
                        "module_id": "51",
                        "album_audio_id":
                            song.kugouAlbumAudioID ?? "0",
                        "hash": song.id.lowercased(),
                    ],
                    clientVer: "11561",
                    session: session, identity: identity,
                    dfid: dfid)
                else { continue }
                let data = Self.obj(authorization, "data")
                let auth = Self.firstText(data, ["auth"])
                let openTime = Self.firstText(
                    data, ["open_time", "openTime"])
                if !auth.isEmpty {
                    authPair = (
                        auth, openTime.isEmpty ? "0" : openTime)
                }
            }
            if authPair == nil {
                noteAuthProbe("play authpair miss fallthrough")
            }
        }
        var fallback: AudioSource?
        var chainSummary: [String] = []
        var totalCandidates = 0
        var refusals: [RouteRefusal] = []
        // 单程执行：selectSource 后整曲收→回源；
        // 试听/不确定→首个记 fallback；无收→nil
        // 落下一程。程链摘要逐程记（候选数/结果），
        // 全灭探针靠它留完整链，不怕 chain 截断。
        // v154：换域结论作后缀进程链（如
        // auth320:2ok/swapok、auth320:2no/swapno），
        // cand 只数服务端原候选、换域变体不掺数；
        // 无换域时后缀为空、程链格式与 v153 同。
        func run(
            route: String,
            outcome: (candidates: [PlayCandidate],
                      refusal: RouteRefusal?)
        ) async -> AudioSource? {
            let candidates = outcome.candidates
            totalCandidates += candidates.count
            if let refusal = outcome.refusal {
                refusals.append(refusal)
            }
            let picked = await selectSource(
                candidates, song: song, quality: quality,
                route: route)
            let swapSuffix = picked.swap == "-"
                ? "" : "/swap\(picked.swap)"
            if let source = picked.accepted {
                chainSummary.append(
                    "\(route):\(candidates.count)ok"
                    + swapSuffix)
                storePlayCandidates(
                    songID: rawSong.id, picked.stash)
                noteAuthProbe(
                    "play ok route=\(route) dfid=\(dfidKind)")
                return source
            }
            if picked.fallback != nil {
                chainSummary.append(
                    "\(route):\(candidates.count)maybe"
                    + swapSuffix)
                if fallback == nil {
                    fallback = picked.fallback
                    storePlayCandidates(
                        songID: rawSong.id, picked.stash)
                }
            } else {
                chainSummary.append(
                    "\(route):\(candidates.count)no"
                    + swapSuffix)
            }
            return nil
        }
        func trackerRoute(
            qualityName: String, auth: Bool
        ) async -> AudioSource? {
            let label = auth
                ? "auth\(qualityName)" : "v5-\(qualityName)"
            var outcome = await trackerURL(
                song: song, session: session,
                quality: qualityName,
                auth: auth ? authPair?.auth : nil,
                openTime: auth ? authPair?.openTime : nil,
                router: auth ? nil : "trackercdn.kugou.com",
                routeLabel: label, identity: identity,
                dfid: dfid)
            if let source = await run(
                route: label, outcome: outcome) {
                return source
            }
            // 无候选或全定性拒才换路由重试一次；
            // 有 fallback（不确定/试听）不重复烧
            // 同程，落下一程（fallback 已留底）。
            // v154 真值核对：程链尾 no / no/swapno
            // 均以 no 结尾→重试；maybe / maybe/
            // swapmaybe / ok* 均不以 no 结尾→不
            // 重试（swapmaybe 必带 fallback、程链
            // 必为 maybe 档，不会出现 no/swapmaybe）。
            let lastWasNo = chainSummary.last?
                .hasSuffix("no") ?? false
            guard lastWasNo, !Task.isCancelled else {
                return nil
            }
            outcome = await trackerURL(
                song: song, session: session,
                quality: qualityName,
                auth: auth ? authPair?.auth : nil,
                openTime: auth ? authPair?.openTime : nil,
                router: auth ? "trackercdn.kugou.com" : nil,
                routeLabel: label + "-r", identity: identity,
                dfid: dfid)
            return await run(
                route: label + "-r", outcome: outcome)
        }
        let firstQuality = qualities[0]
        if authPair != nil {
            if let source = await trackerRoute(
                qualityName: firstQuality, auth: true) {
                return source
            }
        } else {
            chainSummary.append("auth\(firstQuality):skip")
        }
        if Task.isCancelled { throw CancellationError() }
        if let source = await trackerRoute(
            qualityName: firstQuality, auth: false) {
            return source
        }
        if Task.isCancelled { throw CancellationError() }
        if let source = await run(
            route: "mobile",
            outcome: await legacyMobile(
                song: song, session: session)) {
            return source
        }
        if Task.isCancelled { throw CancellationError() }
        if let source = await run(
            route: "web",
            outcome: await legacyWeb(
                song: song, session: session,
                identity: identity, dfid: dfid)) {
            return source
        }
        if qualities.count > 1 {
            let downgrade = qualities[1]
            if Task.isCancelled { throw CancellationError() }
            if authPair != nil {
                if let source = await trackerRoute(
                    qualityName: downgrade, auth: true) {
                    return source
                }
            } else {
                chainSummary.append("auth\(downgrade):skip")
            }
            if Task.isCancelled { throw CancellationError() }
            if let source = await trackerRoute(
                qualityName: downgrade, auth: false) {
                return source
            }
        }
        // v153 救援程：全程零候选才触发（有候选
        // 被预检拒是 CDN 问题，换 hash 无意义）。
        if totalCandidates == 0, fallback == nil,
           !Task.isCancelled,
           let rescued = await rescueSong(song) {
            if let source = await run(
                route: "rescue-mobile",
                outcome: await legacyMobile(
                    song: rescued, session: session)) {
                return source
            }
            if Task.isCancelled { throw CancellationError() }
            if let source = await run(
                route: "rescue-web",
                outcome: await legacyWeb(
                    song: rescued, session: session,
                    identity: identity, dfid: dfid)) {
                return source
            }
            if Task.isCancelled { throw CancellationError() }
            let rescueTracker = await trackerURL(
                song: rescued, session: session,
                quality: "128", auth: nil, openTime: nil,
                router: "trackercdn.kugou.com",
                routeLabel: "rescue-v5-128",
                identity: identity, dfid: dfid)
            if let source = await run(
                route: "rescue-v5-128",
                outcome: rescueTracker) {
                return source
            }
        }
        if let fallback {
            noteAuthProbe(
                "play ok route=fallback dfid=\(dfidKind)"
                + " chain="
                + chainSummary.joined(separator: ","))
            return fallback
        }
        // v153 全灭文案真值表（不误报）：
        // | 情形 | 文案 |
        // | 未登录 | 提示登录（不变） |
        // | 零候选+auth 拒绝 | 登录过期请重登，
        //   置 expiredFlag |
        // | 零候选+vip 拒绝 | 需要会员（免费 VIP
        //   可能未生效，探针 vipday 定音） |
        // | 零候选+copyright 拒绝 | 版权/下架 |
        // | 零候选+login 拒绝 | 登录状态失效请重登 |
        // | 有候选全被预检拒（含 v154 换域
        //   https/http 全拒） | CDN 节点故障，
        //   不报会员，提示跨平台救援 |
        // | 零候选无明确拒绝 | 服务端未返回地址
        //   （带 other 码），会员/版权/下架保留
        //   为可能、不定性 |
        let kinds = Set(refusals.map { $0.kind })
        noteAuthProbe(
            "play fail dfid=\(dfidKind)"
            + " login=\(loggedIn ? 1 : 0)"
            + " vipday=\(vipClaimedToday ? 1 : 0)"
            + " cand=\(totalCandidates)"
            + " ref="
            + (refusals.isEmpty ? "-"
               : refusals.map { "\($0.kind):\($0.code)" }
                   .joined(separator: "|"))
            + " chain="
            + chainSummary.joined(separator: ","))
        if !loggedIn {
            throw KugouLiteError.message(
                "酷狗概念版未登录，请先登录后再播放（免费歌除外）")
        }
        if totalCandidates > 0 {
            // v154：换域全灭仍属 CDN 类，文案说清
            // 节点故障并提示救援。救援触发已核对
            // （只读）：本抛错经 AudioSourceResolver
            // 概念版单次尝试原样上抛 →
            // PlaybackService.play catch →
            // enterFailedState →
            // noteFailureAndScheduleSkip 无条件
            // scheduleCrossPlatformRescue（同歌
            // 在途/已排队去重除外），失败路径能
            // 触发救援，救援逻辑本身不改。
            throw KugouLiteError.message(
                "酷狗概念版取到地址但连不上（CDN 节点故障），正在其他平台找可播版本")
        }
        if kinds.contains("auth") {
            expiredFlag = true
            throw KugouLiteError.message(
                "酷狗概念版登录已过期，请重新登录")
        }
        if kinds.contains("vip") {
            throw KugouLiteError.message(
                vipClaimedToday
                    ? "酷狗概念版这首需要会员权限（今日免费VIP已领仍不可播）"
                    : "酷狗概念版这首需要会员权限（今日免费VIP未领取成功，稍后重试）")
        }
        if kinds.contains("copyright") {
            throw KugouLiteError.message(
                "酷狗概念版这首版权受限或已下架")
        }
        if kinds.contains("login") {
            throw KugouLiteError.message(
                "酷狗概念版登录状态失效，请重新登录")
        }
        let otherCode = refusals.first { $0.code != 0 }?.code
        throw KugouLiteError.message(
            "酷狗概念版无法播放这首（服务端未返回地址"
            + (otherCode.map { "，错误码 \($0)" } ?? "")
            + "，可能需要会员、版权受限或已下架）")
    }

    func lyrics(song: Song) async throws -> String {
        let keyword = "\(song.artist) "
            + Self.strippedAudioExtension(song.title)
        var query: [(String, String)] = [
            ("album_audio_id", song.kugouAlbumAudioID ?? "0"),
            ("appid", String(Self.appID)),
            ("clientver", Self.clientVer),
            ("duration", String(Int(song.duration))),
            ("hash", song.id.lowercased()),
            ("keyword", keyword), ("lrctxt", "1"), ("man", "no"),
        ]
        guard let searchURL = Self.makeURL(
            "https://lyrics.kugou.com/v1/search", query: query)
        else { throw KugouLiteError.message("酷狗概念版歌词地址无效") }
        let searchData = try await rawRequest(
            method: "GET", url: searchURL,
            headers: ["User-Agent": Self.androidUA], body: nil)
        guard let searchJSON = Self.parseJSON(searchData) else {
            throw KugouLiteError.message("酷狗概念版歌词搜索失败")
        }
        var candidates = Self.arr(searchJSON, "candidates")
        if candidates.isEmpty {
            candidates = Self.arr(
                Self.obj(searchJSON, "data"), "candidates")
        }
        guard let first = candidates.first else {
            throw KugouLiteError.message("酷狗概念版这首歌没有歌词")
        }
        let lyricID = Self.firstText(first, ["id"])
        let accessKey = Self.firstText(first, ["accesskey"])
        query = [
            ("ver", "1"), ("client", "android"),
            ("id", lyricID), ("accesskey", accessKey),
            ("fmt", "lrc"), ("charset", "utf8"),
        ]
        // download 带安卓签名。
        let identity = await deviceIdentity()
        var signParams = Self.defaultParams(
            dfid: identity.dfid, mid: identity.mid)
        for (name, value) in query { signParams[name] = value }
        signParams["signature"] = Self.signature(
            signParams, body: "")
        guard let downloadURL = Self.makeURL(
            "https://lyrics.kugou.com/download",
            query: signParams.keys.sorted()
                .map { ($0, signParams[$0] ?? "") })
        else { throw KugouLiteError.message("酷狗概念版歌词地址无效") }
        let data = try await rawRequest(
            method: "GET", url: downloadURL,
            headers: ["User-Agent": Self.androidUA], body: nil)
        guard let json = Self.parseJSON(data) else {
            throw KugouLiteError.message("酷狗概念版歌词下载失败")
        }
        let content = Self.str(json, "content")
        if let decoded = Data(base64Encoded: content),
           let text = String(data: decoded, encoding: .utf8),
           text.contains("[") {
            noteAuthProbe("lyric ok len=\(text.count)")
            return text
        }
        if content.contains("[") { return content }
        throw KugouLiteError.message("酷狗概念版这首歌没有歌词")
    }
}
