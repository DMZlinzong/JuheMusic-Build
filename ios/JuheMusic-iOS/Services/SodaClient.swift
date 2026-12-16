import CommonCrypto
import CryptoKit
import Foundation
import UIKit
import WebKit

/// v140：汽水音乐客户端（第四平台，用户 2026-12-15
/// 22:49 定版「ios 版本也按照安卓版本加上汽水音乐」）。
///
/// 协议出处：安卓 bridge.soda 同口径独立实现，协议事实
/// 借鉴开源 xTreeRoot/mygo-music-soda（MIT，汽水 App
/// 扫专用码登录、收藏写路、/luna/track 取流）、
/// guowenye/qishui-api（MIT）与 guohuiyuan/music-lib
/// （AGPL，只看协议事实不抄代码）；清单见安卓
/// SODA-PROTOCOL.md。只取协议事实、Swift 独立实现。
///
/// 路线：扫码登录走隐藏 WKWebView 官方 SDK 页（见
/// SodaLoginView，轮询 3 秒、限流 code=7 退避
/// 15→60 秒不重取码——安卓真机教训），业务接口纯
/// HTTP（api.qishui.com PC 口径 + beta-luna 公开路
/// 兜底）；v154 搜索首程例外：隐藏 WKWebView 跑
/// 官方 sdk-glue/bdms 在页面上下文发搜索请求
/// （本机签名，见 searchPage v154 注释），其余
/// 十四程原生 HTTP 不变作回退。会话 = Cookie 串
/// 存 Keychain（MusicSession
/// .credential），剔除 passport_csrf_*；业务码
/// 1000016 标过期（设置页红字重登），无续期接口。
/// 所有 ID 按 String（>2^53，JSON 解析前大整数加引号
/// 防精度丢失）。探针 sq- 前缀、默认隐藏点版本号唤
/// 出，只记事件/码/首数，绝不记 cookie/token 值。
final class SodaClient {
    static let shared = SodaClient()

    struct SodaFailure: LocalizedError {
        var code: Int
        var message: String
        var errorDescription: String? { message }
    }

    private static let apiBase = "https://api.qishui.com"
    private static let betaBase = "https://beta-luna.douyin.com"
    private static let uaPC = "LunaPC/3.7.0(452316191)"
    private static let uaPCOld = "LunaPC/3.0.0(290101097)"
    private static let uaBrowser =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/120.0.0.0 Safari/537.36"
    private static let uaAndroid = "Luna/19.1.0 Android"
    private static let sessionCookieNames: Set<String> = [
        "sessionid", "sessionid_ss", "sid_guard", "sid_tt",
    ]

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var lyricCache: [String: String] = [:]
    private var lyricMissAt: [String: Date] = [:]
    private var fingerprintCache: (value: String, at: Date)?

    private init() {}

    // MARK: - 探针（sq- 前缀，落盘，默认隐藏）

    private(set) var lastAuthProbe: String {
        get { defaults.string(forKey: "juhe.sq.probe.auth") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.sq.probe.auth") }
    }
    private(set) var lastLikedProbe: String {
        get { defaults.string(forKey: "juhe.sq.probe.liked") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.sq.probe.liked") }
    }
    private(set) var lastLoginProbe: String {
        get { defaults.string(forKey: "juhe.sq.probe.login") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.sq.probe.login") }
    }

    private func stamp(_ prefix: String, _ event: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return "\(prefix) \(formatter.string(from: Date())) \(event)"
    }

    /// sq-auth 事件链（同 kg-auth 口径：链长上限、超长
    /// 丢最旧段，最新段永不丢）。v150 上限 480→960：
    /// 搜索三程/播放 luna+seo+cache 每程一段带 keys，
    /// 480 会把首程挤掉、只剩末程无法定音。
    /// v152 上限 960→2600：搜索扩到十程、空体段带
    /// ct/cl/sc 约 190 字/程，960 只剩末五程。
    /// v153 上限 2600→3400：搜索再加四程（十四程），
    /// 首程不能被挤掉。
    /// v154 上限 3400→4600：搜索再加 sign-web 四形
    /// + init 段（共十八程），首程 sign-web 的
    /// rt/sign 定音段不能被后续原生程挤掉。
    func noteAuthProbe(_ event: String) {
        let segment = stamp("sq-auth", event)
        var merged = lastAuthProbe.isEmpty
            ? segment : lastAuthProbe + " → " + segment
        while merged.count > 4600 {
            var segments = merged.components(separatedBy: " → ")
            guard segments.count > 1 else { break }
            segments.removeFirst()
            merged = segments.joined(separator: " → ")
        }
        lastAuthProbe = merged
    }

    func noteLikedProbe(_ event: String) {
        lastLikedProbe = stamp("sq-liked", event)
    }

    func noteLoginProbe(_ event: String) {
        let segment = stamp("sq-login", event)
        var merged = lastLoginProbe.isEmpty
            ? segment : lastLoginProbe + " → " + segment
        while merged.count > 480 {
            var segments = merged.components(separatedBy: " → ")
            guard segments.count > 1 else { break }
            segments.removeFirst()
            merged = segments.joined(separator: " → ")
        }
        lastLoginProbe = merged
    }

    /// 同步槽跳过/入口探针（保证同步跑过设置页必有内容）。
    func noteSyncSlotProbe(_ event: String) {
        noteLikedProbe(event)
        noteAuthProbe(event)
    }

    // MARK: - 过期标记

    private(set) var expiredFlag: Bool {
        get { defaults.bool(forKey: "juhe.sq.expired") }
        set { defaults.set(newValue, forKey: "juhe.sq.expired") }
    }

    private func markExpired() {
        // v149：无存量会话时 guest 路回 1000016 不落过期
        // 标记（没登录过不报过期、不粘住拦截其他路径）。
        guard SessionStore.shared.session(for: .qishui) != nil
        else {
            noteAuthProbe("guest code=1000016 no-session")
            return
        }
        expiredFlag = true
        noteAuthProbe("session expired code=1000016")
    }

    func clearExpiredFlag() { expiredFlag = false }

    // MARK: - 设备注册（匿名，持久化复用）

    private(set) var deviceID: String {
        get { defaults.string(forKey: "juhe.sq.deviceId") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.sq.deviceId") }
    }
    private(set) var installID: String {
        get { defaults.string(forKey: "juhe.sq.installId") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.sq.installId") }
    }

    /// device/install 缺一即注册一次并持久化；注册失败
    /// 返回 false（登录页中止出码、业务路照常发请求，
    /// pcQuery 带空 device——安卓同口径）。
    @discardableResult
    func ensureDevice() async -> Bool {
        if !deviceID.isEmpty, !installID.isEmpty { return true }
        let header: [String: Any] = [
            "aid": 386088, "channel": "official", "os": "Windows",
            "os_version": "Windows 10: 10.0", "device_platform": "PC",
            "app_version": "3.7.0", "device_id": "", "install_id": "",
            "sdk_version": "1.0", "sdk_version_code": 1,
            "mc": "00:00:00:00:00:00", "package": "com.soda.music",
            "language": "zh-CN", "device_model": "no detected",
            "time_zone": "Asia/Shanghai", "tz_name": "Asia/Shanghai",
            "tz_offset": 0, "resolution": "no detected",
            "app_region": "cn", "app_language": "zh-CN",
            "display_name": "汽水音乐",
            "pc_uuid": UUID().uuidString.lowercased(), "pc_serial": "",
        ]
        let body: [String: Any] = [
            "header": header,
            "gen_time": Int64(Date().timeIntervalSince1970 * 1000),
            "magic_tag": "ss_app_log",
        ]
        let url = Self.apiBase
            + "/service/2/desktop/device_register/?aid=386088"
            + "&channel=official&os=Windows"
            + "&os_version=" + Self.urlEncode("Windows 10: 10.0")
            + "&device_platform=PC&app_version=3.7.0"
        guard let data = try? JSONSerialization.data(
                withJSONObject: body),
              let resp = try? await http(
                method: "POST", url: url,
                headers: [
                    "User-Agent": "LunaPC/3.7.0(official)",
                    "Content-Type": "application/json",
                ], body: data, cookie: nil),
              let json = resp.json,
              let device = json["device_id_str"] as? String,
              let install = json["install_id_str"] as? String,
              !device.isEmpty, !install.isEmpty
        else {
            noteAuthProbe("device register fail")
            return false
        }
        deviceID = device
        installID = install
        noteAuthProbe("device register ok")
        return true
    }

    // MARK: - HTTP 基础

    private struct Resp {
        var http: Int
        var json: [String: Any]?
        var setCookies: [String]
        // v142：空 body 与非 JSON 分开记——PC 详情
        // code=0 究竟是空响应（缺签名/上下文时服务端
        // 回 HTTP 200 空 body，协议 §7 实证同形）还是
        // 解析失败，探针要能定音。
        var bodyLen: Int = 0
        // v143：JSON 解析形状（ok/lossy/raw/extract/
        // array/fail+首字节类+编码+utf8 有效性），
        // 只记形状不记内容。真机 v142 四程详情
        // http=200 body 巨大却 code=-1（json==nil），
        // 数据回来了是解析层没认出来。
        var parseNote: String = ""
        // v152：响应头形状（只记类型/声明长度，
        // 不记值内容）——空体时判「服务端主动回
        // 200+cl=0 拦设备」vs「传输层截断」。
        // 声明序在 parseNote 后，与 Resp(...) 调用
        // 实参序一致（成员初始化器按声明序）。
        var contentType: String = ""
        var contentLength: Int64 = -1
        // v154：sign-web 程探针形状（resource timing
        // 抓到的最终 URL 签名参数名、cookie 注入数），
        // 只记参数名不记值；原生程恒空。
        var signNote: String = ""
    }

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    private func http(
        method: String, url: String,
        headers: [String: String], body: Data?,
        cookie: String?
    ) async throws -> Resp {
        guard let endpoint = URL(string: url) else {
            throw SodaFailure(code: 0, message: "汽水音乐请求地址无效")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let cookie, !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await urlSession.data(for: request)
        let httpResponse = response as? HTTPURLResponse
        var setCookies: [String] = []
        if let fields = httpResponse?.allHeaderFields {
            for (key, value) in fields {
                if (key as? String)?.lowercased() == "set-cookie",
                   let text = value as? String {
                    setCookies.append(text)
                }
            }
        }
        var encoding = ""
        if let fields = httpResponse?.allHeaderFields {
            for (key, value) in fields
            where (key as? String)?.lowercased()
                == "content-encoding" {
                encoding = (value as? String ?? "")
                    .lowercased()
            }
        }
        let (json, parseNote) = Self.parseJSONBody(
            data, encoding: encoding)
        // 会话 cookie 轮换合并（剔除 passport_csrf_*）。
        if !setCookies.isEmpty {
            mergeSessionCookies(setCookies)
        }
        var contentType = ""
        if let fields = httpResponse?.allHeaderFields {
            for (key, value) in fields
            where (key as? String)?.lowercased()
                == "content-type" {
                contentType = (value as? String ?? "")
                    .lowercased()
            }
        }
        return Resp(
            http: httpResponse?.statusCode ?? 0,
            json: json, setCookies: setCookies,
            bodyLen: data.count, parseNote: parseNote,
            contentType: contentType,
            contentLength:
                httpResponse?.expectedContentLength ?? -1)
    }

    /// v143：响应体多策略解析。真机 v142 歌单详情
    /// 四程 http=200、body 28 万–159 万字节，旧解析
    /// （严格 UTF-8 + 大整数加引号 + 顶层必须是
    /// dict）全灭 code=-1；同端点开源 music-lib
    /// （Go json.Unmarshal）形状为顶层 playlist +
    /// media_resources，解析本身不该失败。候选死因：
    /// 字符串含非法 UTF-8（Go/Android 宽容替换，
    /// Swift 严格解码整包 nil）、大整数正则误伤
    /// 字符串内容、前后缀垃圾、顶层数组、br 压缩
    /// 未解。逐策略试，任一成功即用并记形状：
    /// 1 strict：严格 UTF-8 + 大整数加引号（旧口径）
    /// 2 lossy：有损 UTF-8（非法字节换 U+FFFD）
    ///    + 大整数加引号
    /// 3 raw：原文 Data 直解（防正则误伤；大 ID
    ///    走 NSNumber，Int64 内精确）
    /// 4 extract：截首个平衡 {...}/[...] 再解
    ///    （防前后缀垃圾）
    /// 顶层数组统一包成 ["items": 数组]。
    /// 全灭回 fail 形状：首字节类/编码/utf8 有效性/
    /// 解析错误码，只记形状不记内容。
    static func parseJSONBody(
        _ data: Data, encoding: String
    ) -> ([String: Any]?, String) {
        func wrap(_ parsed: Any?) -> [String: Any]? {
            if let dict = parsed as? [String: Any] {
                return dict
            }
            if let array = parsed as? [Any] {
                return ["items": array]
            }
            return nil
        }
        func decode(_ text: String) -> [String: Any]? {
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let parsed = try? JSONSerialization.jsonObject(
                with: Data(stringifyBigInts(trimmed).utf8))
            return wrap(parsed)
        }
        let strict = String(data: data, encoding: .utf8)
        if let strict, let json = decode(strict) {
            return (json, "ok")
        }
        let lossy = String(decoding: data, as: UTF8.self)
        if strict == nil, let json = decode(lossy) {
            return (json, "lossy")
        }
        if let parsed = try? JSONSerialization.jsonObject(
                with: data),
           let json = wrap(parsed) {
            return (json, "raw")
        }
        if let slice = extractBalancedJSON(lossy),
           let json = decode(slice) {
            return (json, "extract")
        }
        let first = data.first.map { byte -> String in
            switch byte {
            case 0x7B: return "brace"
            case 0x5B: return "bracket"
            case 0x3C: return "lt"
            case 0x22: return "quote"
            case 0x30...0x39: return "digit"
            case 0xEF: return "bom"
            default: return "x\(String(byte, radix: 16))"
            }
        } ?? "empty"
        var errorCode = 0
        do {
            _ = try JSONSerialization.jsonObject(with: data)
        } catch {
            errorCode = (error as NSError).code
        }
        let note = "fail first=\(first) "
            + "enc=\(encoding.isEmpty ? "none" : encoding) "
            + "utf8=\(strict == nil ? 0 : 1) err=\(errorCode)"
        return (nil, note)
    }

    /// 截首个平衡 JSON 对象/数组（字符串内括号与
    /// 转义不计数）；找不到回 nil。
    static func extractBalancedJSON(_ text: String) -> String? {
        guard let start = text.firstIndex(
            where: { $0 == "{" || $0 == "[" })
        else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let char = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
            } else if char == "\"" {
                inString = true
            } else if char == "{" || char == "[" {
                depth += 1
            } else if char == "}" || char == "]" {
                depth -= 1
                if depth == 0 {
                    return String(text[start...index])
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// 16 位以上裸整数加引号防 >2^53 精度丢失（安卓同款）。
    static func stringifyBigInts(_ json: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"([:\[,][ \t]*)(\d{16,})(?=[ \t]*[,}\]])"#)
        else { return json }
        return regex.stringByReplacingMatches(
            in: json,
            range: NSRange(json.startIndex..., in: json),
            withTemplate: "$1\"$2\"")
    }

    static func urlEncode(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? text
    }

    private func headers(ua: String) -> [String: String] {
        // v143：只要 gzip/deflate，不给 br 机会——
        // 大 body 若回 br 且系统未解，整包变二进制
        // json==nil（v142 详情四程同形嫌疑之一）。
        ["User-Agent": ua, "Accept": "application/json",
         "Accept-Encoding": "gzip, deflate"]
    }

    private func pcPostHeaders(body: Data) -> [String: String] {
        var result = headers(ua: Self.uaPC)
        result["Content-Type"] = "application/json; charset=utf-8"
        result["X-SS-STUB"] = Insecure.MD5.hash(data: body)
            .map { String(format: "%02X", $0) }.joined()
        result["X-Luna-Background-Type"] = "foreground"
        result["X-Luna-Is-Background-Req"] = "0"
        result["X-Luna-Is-Local-User"] = "0"
        return result
    }

    /// v142：PC GET 头组（music-lib 口径：3.7 UA +
    /// x-luna 三头）。v141 真机 PC 歌单详情 code=0
    /// （空响应形），最简 aid-only query + 旧 UA 被
    /// 服务端当缺 App 上下文；带全上下文重试。
    private func pcGetHeaders() -> [String: String] {
        var result = headers(ua: Self.uaPC)
        result["X-Luna-Background-Type"] = "foreground"
        result["X-Luna-Is-Background-Req"] = "0"
        result["X-Luna-Is-Local-User"] = "1"
        return result
    }

    /// v142 逐程探针：endpoint/http/业务码/body 长度/
    /// 条数，只记形状不记凭证。v150 加 keys（顶层键名
    /// 只名不值、封顶防链爆）与 extra（outcome 等），
    /// 一程一段、段内定音，不再拆多段被链长挤掉。
    private func probeResp(
        _ endpoint: String, _ resp: Resp, count: Int? = nil,
        keys: Bool = false, extra: String = ""
    ) {
        var event = "\(endpoint) http=\(resp.http) "
            + "code=\(businessCode(resp.json)) "
            + "len=\(resp.bodyLen)"
        if !resp.parseNote.isEmpty, resp.parseNote != "ok" {
            event += " parse=\(resp.parseNote)"
        }
        if let count { event += " count=\(count)" }
        if keys { event += " keys=" + Self.topKeys(resp.json) }
        if !extra.isEmpty { event += " " + extra }
        noteAuthProbe(event)
    }

    /// 顶层键名探针形：无 json（空体/不可解析）记 "-"
    /// 与 len=0 并读即定音空体；空 dict 记 "empty"；
    /// 超 10 键截断记 +N。
    static func topKeys(_ json: [String: Any]?) -> String {
        guard let json else { return "-" }
        let sorted = json.keys.sorted()
        if sorted.isEmpty { return "empty" }
        let head = sorted.prefix(10).joined(separator: ",")
        return sorted.count > 10
            ? head + "+\(sorted.count - 10)" : head
    }

    /// 错误探针形：业务码原样，网络错记 URLError 码，
    /// 其余记 NSError 域尾段+码（不记描述文本）。
    private func probeErrorCode(_ error: Error) -> String {
        if let failure = error as? SodaFailure {
            return "\(failure.code)"
        }
        if let urlError = error as? URLError {
            return "url\(urlError.code.rawValue)"
        }
        let nsError = error as NSError
        let domain = nsError.domain
            .components(separatedBy: ".").last ?? nsError.domain
        return "\(domain):\(nsError.code)"
    }

    /// PC 公共 query 组（3.7.0 版，安卓 pcQuery 同口径）。
    private func pcQuery() -> String {
        "aid=386088&app_name=luna_pc&region=cn&geo_region=cn"
            + "&os_region=cn&sim_region="
            + "&device_id=" + Self.urlEncode(deviceID)
            + "&iid=" + Self.urlEncode(installID)
            + "&fp=" + Self.urlEncode(deviceID)
            + "&cdid=&version_name=3.7.0&version_code=30070000"
            + "&channel=official&build_mode=master"
            + "&network_carrier=&ac=wifi"
            + "&tz_name=Asia%2FShanghai&resolution="
            + "&device_platform=windows&device_type=Windows"
            + "&os_version=Windows%2010"
    }

    // MARK: - 业务码判定

    /// v143：成功码逐层找——顶层 status_code/code/
    /// error_code/err_code、status_info 内层、data
    /// 内层同组键。只认整数形（字符串数字 intValue
    /// 亦认）；全层无码回 0（详情类响应本就可能
    /// 无码、靠出歌判定，见 detailPage）。
    private func businessCode(_ json: [String: Any]?) -> Int {
        guard let json else { return -1 }
        let keys = ["status_code", "error_code",
                    "err_code", "code"]
        func codeIn(_ dict: [String: Any]) -> Int? {
            for key in keys {
                if let code = Self.intValue(dict[key]) {
                    return code
                }
            }
            return nil
        }
        if let code = codeIn(json) { return code }
        if let info = json["status_info"] as? [String: Any],
           let code = codeIn(info) {
            return code
        }
        if let data = json["data"] as? [String: Any] {
            if let code = codeIn(data) { return code }
            if let info = data["status_info"]
                as? [String: Any],
               let code = codeIn(info) {
                return code
            }
        }
        return 0
    }

    /// v149：显式业务码（无码回 nil）——搜索真空/
    /// 签到成功判定用，防「无码=0=成功」误判。
    private func explicitBusinessCode(
        _ json: [String: Any]?
    ) -> Int? {
        guard let json else { return nil }
        let keys = ["status_code", "error_code",
                    "err_code", "code"]
        func codeIn(_ dict: [String: Any]) -> Int? {
            for key in keys {
                if let code = Self.intValue(dict[key]) {
                    return code
                }
            }
            return nil
        }
        if let code = codeIn(json) { return code }
        if let info = json["status_info"] as? [String: Any],
           let code = codeIn(info) { return code }
        if let data = json["data"] as? [String: Any] {
            if let code = codeIn(data) { return code }
            if let info = data["status_info"]
                as? [String: Any],
               let code = codeIn(info) { return code }
        }
        return nil
    }

    private func businessMessage(_ json: [String: Any]) -> String {
        if let info = json["status_info"] as? [String: Any] {
            for key in ["status_msg", "message"] {
                if let text = info[key] as? String, !text.isEmpty {
                    return text
                }
            }
        }
        if let text = json["message"] as? String, text != "success" {
            return text
        }
        return ""
    }

    /// 校验业务成功；1000016 标过期、2046/7 专用文案。
    private func requireOk(_ resp: Resp, _ what: String) throws
        -> [String: Any] {
        guard let json = resp.json else {
            throw SodaFailure(
                code: 0,
                message: "汽水音乐\(what)失败：响应不可解析"
                    + "（HTTP \(resp.http) len=\(resp.bodyLen)"
                    + " parse=\(resp.parseNote)）")
        }
        let code = businessCode(json)
        // v143：code 字段形成功码可能是 200。
        // v149：HTTP 403/429 带无码 JSON 时 businessCode
        // 默认 0 会误判成功——先判 HTTP 状态再看业务码。
        if !(200..<300).contains(resp.http) {
            throw SodaFailure(
                code: resp.http,
                message: "汽水音乐\(what)失败：请求受限"
                    + "（HTTP \(resp.http)），请稍后再试")
        }
        if code == 0 || code == 200 {
            // v149：任一业务请求成功即自愈过期标记
            // （误标/已在别处恢复时不粘住）。
            if expiredFlag { clearExpiredFlag() }
            return json
        }
        if code == 1000016 {
            markExpired()
            throw SodaFailure(
                code: code, message: "汽水音乐登录已过期，请重新登录")
        }
        if code == 2046 {
            throw SodaFailure(
                code: code,
                message: "汽水音乐需要额外安全验证，请先在汽水音乐 "
                    + "App 内完成验证后重试")
        }
        if code == 7 {
            throw SodaFailure(
                code: code, message: "汽水音乐请求太频繁，请稍后再试")
        }
        let message = businessMessage(json)
        throw SodaFailure(
            code: code,
            message: "汽水音乐\(what)失败"
                + (message.isEmpty ? "" : "：\(message)")
                + "（错误码 \(code)）")
    }

    // MARK: - Cookie 工具

    static func parseCookieString(_ text: String) -> [String: String] {
        var jar: [String: String] = [:]
        for pair in text.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq])
                .trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...])
            if !name.isEmpty { jar[name] = value }
        }
        return jar
    }

    static func joinCookies(_ jar: [String: String]) -> String {
        jar.keys.sorted().map { "\($0)=\(jar[$0] ?? "")" }
            .joined(separator: "; ")
    }

    static func hasSessionCookie(_ jar: [String: String]) -> Bool {
        sessionCookieNames.contains { !(jar[$0] ?? "").isEmpty }
    }

    /// 落盘口径：剔除 passport_csrf_*。
    static func libraryCookie(_ raw: String) -> String {
        var jar = parseCookieString(raw)
        jar = jar.filter { !$0.key.hasPrefix("passport_csrf_") }
        return joinCookies(jar)
    }

    /// 业务响应 Set-Cookie 合并进存量会话（轮换）；
    /// 结果无会话键则不落盘。
    private func mergeSessionCookies(_ setCookies: [String]) {
        guard let session = SessionStore.shared.session(for: .qishui),
              let credential = session.credential, !credential.isEmpty
        else { return }
        var jar = Self.parseCookieString(credential)
        var changed = false
        for header in setCookies {
            // Set-Cookie 可能被合并成逗号分隔多条；逐段取
            // 首个 name=value（expires 含逗号，宽容解析）。
            for segment in header.split(separator: ",") {
                let first = segment.split(separator: ";").first
                    .map(String.init) ?? ""
                let pair = Self.parseCookieString(first)
                for (name, value) in pair {
                    if name.hasPrefix("passport_csrf_") { continue }
                    if value.isEmpty {
                        if jar[name] != nil {
                            jar[name] = nil
                            changed = true
                        }
                    } else if jar[name] != value {
                        jar[name] = value
                        changed = true
                    }
                }
            }
        }
        guard changed, Self.hasSessionCookie(jar) else { return }
        var updated = session
        updated.credential = Self.joinCookies(jar)
        SessionStore.shared.save(updated)
        noteAuthProbe("cookie rotated")
    }

    private func cookie(of session: MusicSession?) -> String? {
        guard let credential = session?.credential,
              !credential.isEmpty else { return nil }
        return credential
    }

    private func requireCookie(
        _ session: MusicSession?, _ what: String
    ) throws -> String {
        guard let cookie = cookie(of: session) else {
            throw SodaFailure(
                code: 1000016,
                message: "未登录汽水音乐，请先在设置页登录")
        }
        if expiredFlag {
            throw SodaFailure(
                code: 1000016,
                message: "汽水音乐登录已过期，请重新登录")
        }
        _ = what
        return cookie
    }

    // MARK: - JSON 小工具

    static func intValue(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text) }
        return nil
    }

    static func int64Value(_ raw: Any?) -> Int64 {
        if let number = raw as? NSNumber { return number.int64Value }
        if let text = raw as? String { return Int64(text) ?? 0 }
        return 0
    }

    static func doubleValue(_ raw: Any?) -> Double {
        if let number = raw as? NSNumber { return number.doubleValue }
        if let text = raw as? String { return Double(text) ?? 0 }
        return 0
    }

    static func idString(_ dict: [String: Any]?, _ key: String) -> String {
        guard let raw = dict?[key], !(raw is NSNull) else { return "" }
        var text = (raw as? String)
            ?? (raw as? NSNumber)?.stringValue ?? "\(raw)"
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix(".0") { text = String(text.dropLast(2)) }
        return text == "null" ? "" : text
    }

    static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            if let value, !value.isEmpty { return value }
        }
        return ""
    }

    // MARK: - 账号 / 歌单 / 收藏

    struct Me {
        var userID: String
        var nickname: String
    }

    func fetchMe(cookie: String) async throws -> Me {
        let resp = try await http(
            method: "GET",
            url: Self.apiBase + "/luna/pc/me?aid=386088",
            headers: headers(ua: Self.uaPCOld), body: nil,
            cookie: cookie)
        let json = try requireOk(resp, "账号校验")
        let info = (json["my_info"] as? [String: Any])
            ?? (json["user"] as? [String: Any]) ?? json
        let me = Me(
            userID: Self.idString(info, "id"),
            nickname: Self.firstNonEmpty(
                info["nickname"] as? String,
                info["public_name"] as? String))
        guard !me.userID.isEmpty else {
            throw SodaFailure(
                code: 0, message: "汽水音乐账号校验失败：未拿到账号信息")
        }
        return me
    }

    /// 扫码收割落盘：剔除 csrf → /luna/pc/me 校验 →
    /// 存会话（校验通过才落盘，安卓同口径）。
    func acceptLoginCookies(_ rawCookie: String) async -> Bool {
        let cookie = Self.libraryCookie(rawCookie)
        guard Self.hasSessionCookie(Self.parseCookieString(cookie))
        else {
            noteLoginProbe("no session cookie")
            return false
        }
        do {
            let me = try await fetchMe(cookie: cookie)
            var session = MusicSession(
                source: .qishui, accountID: me.userID, server: nil,
                provider: "sodaqr", revision: 0,
                credential: cookie, expiresAt: nil,
                displayName: me.nickname.isEmpty ? nil : me.nickname)
            session.displayName = me.nickname.isEmpty
                ? nil : me.nickname
            SessionStore.shared.save(session)
            clearExpiredFlag()
            // v142：只记 cookie 名单（不记值），核对
            // 收割形状是否缺会话键。
            noteAuthProbe(
                "cookie names="
                    + Self.parseCookieString(cookie).keys
                        .sorted().joined(separator: ","))
            noteLoginProbe("login ok")
            noteAuthProbe("login ok")
            return true
        } catch {
            let code = (error as? SodaFailure)?.code ?? 0
            noteLoginProbe("me verify fail code=\(code)")
            return false
        }
    }

    /// v142 双路：路1 me/playlist 最简版（mygo）→
    /// 失败/空/无我喜欢单时路2 user/playlist + PC
    /// 公共 query（music-lib）。真值表：
    /// | 路1 | 路2 | 结果 |
    /// | 有我喜欢单 | 不走 | 路1 |
    /// | 抛错/空/无单 | 有单 | 路2 |
    /// | 抛错 | 抛错 | 抛路2 错（探针双记） |
    private func fetchMyPlaylistsRaw(
        cookie: String, userID: String = ""
    ) async throws -> [[String: Any]] {
        var firstError: Error?
        do {
            let list = try await fetchMyPlaylistsRoute(
                cookie: cookie, userID: nil)
            if findLikedPlaylist(list, userID: userID) != nil {
                return list
            }
            noteAuthProbe(
                "me/playlist ok count=\(list.count) no-liked")
            if list.isEmpty == false, userID.isEmpty {
                return list
            }
            firstError = SodaFailure(
                code: 0, message: "汽水音乐未返回我喜欢歌单")
            if !list.isEmpty {
                // 路1 有单但无我喜欢，路2 失败时回路1
                // 至少保歌单列表可用。
                do {
                    return try await fetchMyPlaylistsRoute(
                        cookie: cookie, userID: userID)
                } catch {
                    return list
                }
            }
        } catch {
            firstError = error
        }
        guard !userID.isEmpty else {
            throw firstError ?? SodaFailure(
                code: 0, message: "汽水音乐歌单同步失败")
        }
        return try await fetchMyPlaylistsRoute(
            cookie: cookie, userID: userID)
    }

    private func fetchMyPlaylistsRoute(
        cookie: String, userID: String?
    ) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        var cursor = "0"
        let endpoint = userID == nil
            ? "me/playlist" : "user/playlist"
        for _ in 0..<50 {
            let url: String
            let requestHeaders: [String: String]
            if let userID {
                url = Self.apiBase
                    + "/luna/pc/user/playlist?user_id="
                    + Self.urlEncode(userID)
                    + "&cursor=" + Self.urlEncode(cursor)
                    + "&count=100&" + pcQuery()
                requestHeaders = pcGetHeaders()
            } else {
                url = Self.apiBase
                    + "/luna/pc/me/playlist?aid=386088"
                    + "&version_code=30020100&count=50&cursor="
                    + Self.urlEncode(cursor)
                requestHeaders = headers(ua: Self.uaPCOld)
            }
            let resp = try await http(
                method: "GET", url: url,
                headers: requestHeaders, body: nil,
                cookie: cookie)
            let json = try requireOk(resp, "歌单同步")
            if let arr = json["playlists"] as? [[String: Any]] {
                all += arr
            }
            let hasMore = (json["has_more"] as? Bool)
                ?? (Self.intValue(json["has_more"]) == 1)
            let next = Self.idString(json, "next_cursor")
            if !hasMore || next.isEmpty || next == "0"
                || next == cursor { break }
            cursor = next
        }
        noteAuthProbe("\(endpoint) ok count=\(all.count)")
        return all
    }

    /// 「我喜欢」定位：type==1 且 owner 是本人优先，
    /// 退回第一个 type==1；没有明确报错不假装空。
    private func findLikedPlaylist(
        _ playlists: [[String: Any]], userID: String
    ) -> [String: Any]? {
        var fallback: [String: Any]?
        for item in playlists
        where Self.intValue(item["type"]) == 1 {
            let owner = item["owner"] as? [String: Any]
            let ownerID = Self.idString(owner, "id")
            if !userID.isEmpty, ownerID == userID {
                return item
            }
            // v149：owner 存在且不匹配不兜底（防认错
            // 他人我喜欢单）；owner 缺失才兜底。
            if ownerID.isEmpty, fallback == nil {
                fallback = item
            }
        }
        return fallback
    }

    /// 收藏全量（全部喜欢汽水列）：定位我喜欢单 →
    /// 分页拉全。favoriteTime 无真实时间留 nil，组装层
    /// 首次见面打戳（v148，见 applyFirstSeenStamps）。
    func likedSongs(session: MusicSession) async throws
        -> (songs: [Song], total: Int, claimName: String) {
        let cookie = try requireCookie(session, "收藏同步")
        await ensureDevice()
        do {
            let playlists = try await fetchMyPlaylistsRaw(
                cookie: cookie, userID: session.accountID)
            guard let liked = findLikedPlaylist(
                    playlists, userID: session.accountID),
                  !Self.idString(liked, "id").isEmpty
            else {
                throw SodaFailure(
                    code: 0,
                    message: "汽水音乐未返回我喜欢歌单，收藏同步失败")
            }
            let playlistID = Self.idString(liked, "id")
            // v149：我喜欢 0 首是真空不是同步失败。
            if Self.intValue(liked["count_tracks"]) == 0 {
                noteLikedProbe("ok count=0 claim=empty")
                return ([], 0, "我喜欢的音乐")
            }
            defaults.set(playlistID, forKey: "juhe.sq.likedPlaylistId")
            var songs: [Song]
            do {
                songs = try await fetchPlaylistSongs(
                    playlistID: playlistID, cookie: cookie)
            } catch let failure as SodaFailure
            where failure.code != 1000016 {
                // v142：详情全程失败时收藏混合流兜底
                // （collection/mixed 的 track 条目），
                // 至少把收藏曲同步出来；混合流也失败
                // 抛原详情错，探针双记。
                noteAuthProbe(
                    "liked detail fail code=\(failure.code) "
                        + "fallback mixed")
                songs = try await fetchCollectionMixedSongs(
                    cookie: cookie)
            }
            // v148：不再每次同步重打 now-i 伪时间——那会让
            // 汽水整列永远压在全部喜欢最前、埋住刚收藏的
            // 其他平台歌（用户 01:40 实证）。无真实时间的
            // 条目留 nil，组装层首次见面打戳持久化排序。
            let claimName = Self.firstNonEmpty(
                liked["title"] as? String,
                liked["public_title"] as? String)
            noteLikedProbe(
                "ok count=\(songs.count) claim=\(claimName)")
            return (songs, songs.count, claimName)
        } catch {
            let code = (error as? SodaFailure)?.code ?? 0
            noteLikedProbe("fail code=\(code)")
            throw error
        }
    }

    /// 指纹（前台快轮询）：我喜欢单自报曲数 + 单 id；
    /// 失败回 nil 跳过该槽（不误触发）。
    func likedFingerprint(session: MusicSession) async -> String? {
        guard let cookie = cookie(of: session), !expiredFlag
        else { return nil }
        // v140：30 秒节流——前台快轮询 2 秒一 tick，
        // 不节流会每 2 秒打一次我的歌单接口（限流
        // 风险，安卓收藏同步有 60 秒守卫同理）；节流
        // 期内回上次指纹，变化最迟 30 秒被探到。
        lock.lock()
        if let cached = fingerprintCache,
           cached.value.hasSuffix("|\(session.accountID)"),
           Date().timeIntervalSince(cached.at) < 30 {
            lock.unlock()
            return cached.value
        }
        lock.unlock()
        guard let playlists = try? await fetchMyPlaylistsRaw(
                cookie: cookie, userID: session.accountID),
              let liked = findLikedPlaylist(
                playlists, userID: session.accountID)
        else { return nil }
        var count = Self.intValue(liked["count_tracks"]) ?? -1
        if count < 0,
           let resource = liked["resource_cnt"] as? [String: Any] {
            count = Self.intValue(resource["track_cnt"]) ?? -1
        }
        let value = "c\(count)|\(Self.idString(liked, "id"))"
            + "|\(session.accountID)"
        lock.lock()
        fingerprintCache = (value, Date())
        lock.unlock()
        return value
    }

    /// 歌单详情分页拉全。v142 四程兜底（真机 v141：
    /// PC 最简版 code=0 空响应形、公开路 1000006
    /// 缺 App 上下文——协议 §2 错误码表 1000006 即
    /// 裸调缺上下文）：
    /// 1 pc-full：PC 详情 + pcQuery + x-luna 头（music-lib）
    /// 2 pc-min：PC 详情 aid-only + 旧 UA（mygo 原路）
    /// 3 web-get：PC 详情 cnt/web/pc_web + 浏览器 UA
    /// 4 public：beta-luna POST + aid 上下文 + x-luna 头
    /// 真值表：任一程出歌即回；出空列表继续下一程
    /// （私密单公开路回空不算成功）；1000016 立即抛
    /// 不兜底；全程失败抛最后一程错，探针逐程记。
    func fetchPlaylistSongs(
        playlistID: String, cookie: String?
    ) async throws -> [Song] {
        var lastError: Error?
        var routes: [(String, () async throws -> [Song])] = []
        if let cookie, !cookie.isEmpty {
            routes.append(("pc-full", {
                try await self.fetchPlaylistSongsPC(
                    playlistID: playlistID, cookie: cookie,
                    fullContext: true)
            }))
            routes.append(("pc-min", {
                try await self.fetchPlaylistSongsPC(
                    playlistID: playlistID, cookie: cookie,
                    fullContext: false)
            }))
        }
        routes.append(("web-get", {
            try await self.fetchPlaylistSongsWeb(
                playlistID: playlistID, cookie: cookie)
        }))
        routes.append(("public", {
            try await self.fetchPlaylistSongsPublic(
                playlistID: playlistID, cookie: cookie)
        }))
        for (name, route) in routes {
            do {
                let songs = try await route()
                noteAuthProbe(
                    "playlist \(name) ok count=\(songs.count)")
                if !songs.isEmpty { return songs }
                lastError = SodaFailure(
                    code: 0,
                    message: "汽水音乐歌单详情为空（\(name)）")
            } catch let failure as SodaFailure
            where failure.code == 1000016 {
                throw failure
            } catch {
                lastError = error
                let code = (error as? SodaFailure)?.code ?? 0
                noteAuthProbe(
                    "playlist \(name) fail code=\(code)")
            }
        }
        throw lastError ?? SodaFailure(
            code: 0, message: "汽水音乐歌单详情失败")
    }

    /// v143 详情单页判定。真值表：
    /// | json | 业务码 | 解析出歌 | 动作 |
    /// | nil | -1 | — | 探针形状，抛 code=0 |
    /// | 有 | 1000016 | 任意 | requireOk 抛过期 |
    /// | 有 | 任意非过期 | >0 | 成功回歌 |
    /// | 有 | 非 0 | 0 | requireOk 抛业务错 |
    /// | 有 | 0/无码 | 0 | 回空页（上层换程） |
    /// 探针记顶层键名（只名不值）+ 歌曲候选路径
    /// + parse 形状，首程/失败时能定音响应形状。
    private func detailPage(
        _ resp: Resp, route: String, firstPage: Bool
    ) throws -> (songs: [Song], hasMore: Bool, next: String) {
        guard let json = resp.json else {
            probeResp("detail/\(route)", resp)
            return try requireOkPage(resp)
        }
        let (songs, path) =
            Self.parseMediaResourcesWithPath(json)
        if firstPage || songs.isEmpty {
            let keys = json.keys.sorted()
                .prefix(12).joined(separator: ",")
            var event = "detail/\(route) "
                + "http=\(resp.http) "
                + "code=\(businessCode(json)) "
                + "len=\(resp.bodyLen) "
                + "keys=\(keys) path=\(path) "
                + "count=\(songs.count)"
            if resp.parseNote != "ok",
               !resp.parseNote.isEmpty {
                event += " parse=\(resp.parseNote)"
            }
            noteAuthProbe(event)
        }
        if businessCode(json) == 1000016 || songs.isEmpty {
            _ = try requireOk(resp, "歌单详情")
        }
        let (hasMore, next) = Self.pageCursor(json)
        return (songs, hasMore, next)
    }

    private func requireOkPage(
        _ resp: Resp
    ) throws -> (songs: [Song], hasMore: Bool, next: String) {
        _ = try requireOk(resp, "歌单详情")
        return ([], false, "")
    }

    /// 分页游标逐层找：顶层 / data / playlist 内层
    /// has_more + next_cursor/cursor。
    static func pageCursor(
        _ json: [String: Any]
    ) -> (hasMore: Bool, next: String) {
        let containers = [json,
                          json["data"] as? [String: Any],
                          json["playlist"] as? [String: Any]]
        var hasMore: Bool?
        var next = ""
        for container in containers {
            guard let container else { continue }
            if hasMore == nil {
                hasMore = (container["has_more"] as? Bool)
                    ?? intValue(container["has_more"])
                        .map { $0 == 1 }
            }
            if next.isEmpty {
                next = idString(container, "next_cursor")
                if next.isEmpty {
                    next = idString(container, "cursor")
                }
            }
        }
        return (hasMore ?? false, next)
    }

    private func fetchPlaylistSongsPC(
        playlistID: String, cookie: String, fullContext: Bool
    ) async throws -> [Song] {
        var all: [Song] = []
        var cursor = "0"
        for _ in 0..<100 {
            let url: String
            let requestHeaders: [String: String]
            if fullContext {
                url = Self.apiBase
                    + "/luna/pc/playlist/detail?playlist_id="
                    + Self.urlEncode(playlistID)
                    + "&count=100&cursor="
                    + Self.urlEncode(cursor) + "&" + pcQuery()
                requestHeaders = pcGetHeaders()
            } else {
                url = Self.apiBase
                    + "/luna/pc/playlist/detail?aid=386088"
                    + "&playlist_id="
                    + Self.urlEncode(playlistID)
                    + "&count=100&cursor="
                    + Self.urlEncode(cursor)
                requestHeaders = headers(ua: Self.uaPCOld)
            }
            let resp = try await http(
                method: "GET", url: url,
                headers: requestHeaders, body: nil,
                cookie: cookie)
            let page = try detailPage(
                resp,
                route: fullContext ? "pc-full" : "pc-min",
                firstPage: cursor == "0")
            all += page.songs
            if !page.hasMore || page.next.isEmpty
                || page.next == "0"
                || page.next == cursor { break }
            cursor = page.next
        }
        return all
    }

    /// music-lib GET 公开版：cnt + web/pc_web 上下文。
    private func fetchPlaylistSongsWeb(
        playlistID: String, cookie: String?
    ) async throws -> [Song] {
        var all: [Song] = []
        var cursor = "0"
        for _ in 0..<100 {
            let url = Self.apiBase
                + "/luna/pc/playlist/detail?playlist_id="
                + Self.urlEncode(playlistID)
                + "&cursor=" + Self.urlEncode(cursor)
                + "&cnt=100&aid=386088"
                + "&device_platform=web&channel=pc_web"
            let resp = try await http(
                method: "GET", url: url,
                headers: headers(ua: Self.uaBrowser),
                body: nil, cookie: cookie)
            let page = try detailPage(
                resp, route: "web-get",
                firstPage: cursor == "0")
            all += page.songs
            if !page.hasMore || page.next.isEmpty
                || page.next == "0"
                || page.next == cursor { break }
            cursor = page.next
        }
        return all
    }

    private func fetchPlaylistSongsPublic(
        playlistID: String, cookie: String?
    ) async throws -> [Song] {
        var all: [Song] = []
        var cursor: String?
        for _ in 0..<100 {
            var body: [String: Any] = [
                "playlist_id": playlistID, "count": 50,
                "aid": 386088,
            ]
            if let cursor { body["cursor"] = cursor }
            let data = try JSONSerialization.data(
                withJSONObject: body)
            var requestHeaders = headers(ua: Self.uaAndroid)
            requestHeaders["Content-Type"] =
                "application/json; charset=utf-8"
            requestHeaders["X-Luna-Background-Type"] =
                "foreground"
            requestHeaders["X-Luna-Is-Background-Req"] = "0"
            let resp = try await http(
                method: "POST",
                url: Self.betaBase
                    + "/luna/playlist/detail?aid=386088",
                headers: requestHeaders, body: data,
                cookie: cookie)
            let page = try detailPage(
                resp, route: "public",
                firstPage: cursor == nil)
            all += page.songs
            if !page.hasMore || page.next.isEmpty
                || page.next == "0"
                || page.next == cursor { break }
            cursor = page.next
        }
        return all
    }

    /// 收藏混合流兜底：mixed_collections 里 track
    /// 条目（item_type=track 或 media.track）。
    private func fetchCollectionMixedSongs(
        cookie: String
    ) async throws -> [Song] {
        let resp = try await http(
            method: "GET",
            url: Self.apiBase
                + "/luna/pc/me/collection/mixed?aid=386088&"
                + pcQuery(),
            headers: pcGetHeaders(), body: nil, cookie: cookie)
        let json = try requireOk(resp, "收藏同步")
        var out: [Song] = []
        var seen = Set<String>()
        for item in json["mixed_collections"]
            as? [[String: Any]] ?? [] {
            var track = item["track"] as? [String: Any]
            if track == nil,
               let media = item["media"] as? [String: Any] {
                track = media["track"] as? [String: Any]
            }
            if track == nil {
                track = Self.extractTrack(item)
            }
            guard let track,
                  let song = Self.trackToSong(track),
                  !seen.contains(song.id) else { continue }
            seen.insert(song.id)
            out.append(song)
        }
        noteAuthProbe("collection/mixed ok count=\(out.count)")
        if out.isEmpty {
            throw SodaFailure(
                code: 0, message: "汽水收藏混合流为空")
        }
        return out
    }

    func playlistSongs(
        playlistID: String, session: MusicSession?
    ) async throws -> [Song] {
        await ensureDevice()
        let songs = try await fetchPlaylistSongs(
            playlistID: playlistID, cookie: cookie(of: session))
        noteAuthProbe("playlist ok count=\(songs.count)")
        return songs
    }

    // MARK: - 收藏写 + 复查

    /// 真值表（安卓 toggleLiked 同口径）：
    /// | 写结果 | 复查 | 期望 |
    /// | 明确失败（业务码≠0） | 不查 | 抛错，可回滚 |
    /// | 成功 | == desired | 确认成功 |
    /// | 成功 | ≠ desired / 复查失败 | 抛「未确认」不回滚 |
    /// 写操作失败不自动重放（防状态翻转两次）。
    func setCollected(
        song: Song, collected: Bool, session: MusicSession
    ) async throws {
        let cookie = try requireCookie(
            session, collected ? "收藏" : "取消收藏")
        await ensureDevice()
        var body: [String: Any] = [
            "media": [["id": song.id, "type": "track"]],
        ]
        if collected { body["scene"] = "" }
        let path = collected
            ? "/luna/pc/me/collection/media"
            : "/luna/pc/me/collection/media/delete"
        let data = try JSONSerialization.data(withJSONObject: body)
        let resp = try await http(
            method: "POST",
            url: Self.apiBase + path + "?" + pcQuery(),
            headers: pcPostHeaders(body: data), body: data,
            cookie: cookie)
        if businessCode(resp.json) != 0 {
            probeResp(
                collected ? "collection/add"
                    : "collection/delete", resp)
        }
        _ = try requireOk(resp, collected ? "收藏" : "取消收藏")
        noteAuthProbe("like write ok desired=\(collected ? 1 : 0)")
        // v149：复查三拍递增延迟，防服务端传播延迟
        // 假未确认。
        var present: Bool?
        for delayMs in [0, 600, 1200] {
            if delayMs > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            if let liked = try? await likedSongs(
                session: session) {
                let found = liked.songs.contains {
                    $0.id == song.id
                }
                if found == collected {
                    present = found
                    break
                }
                present = found
            }
        }
        do {
            guard let present else {
                throw SodaFailure(code: 0, message: "复查失败")
            }
            _ = present
        } catch {
            throw SodaFailure(
                code: 0,
                message: "汽水收藏未确认：已提交但复查失败，"
                    + "稍后自动核对")
        }
        guard present == collected else {
            throw SodaFailure(
                code: 0,
                message: "汽水收藏未确认：服务端列表尚未更新，"
                    + "稍后自动核对")
        }
        noteAuthProbe("like confirmed value=\(collected ? 1 : 0)")
    }

    /// v147：汽水每日签到/领取（登录后每天打开自动领，
    /// 与概念版每日 VIP 同口径；只做平台签到/领取接口，
    /// 不自动刷广告）。开源三仓+本地协议均无签到接口
    /// 记载（2026-12-16 核对），照安卓 SodaCheckin
    /// 候选路径探针式逐个试，sq-auth 记每程 http/code，
    /// 每日一轮、失败静默。待真机验哪条是真接口。
    func claimDailyIfNeeded() async {
        guard let session = SessionStore.shared
                .session(for: .qishui),
              let cookie = cookie(of: session),
              !expiredFlag else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        guard defaults.string(forKey: "juhe.sq.checkinDay")
                != today else { return }
        // v149：日期门不在尝试前落——网络全失败时当天
        // 后续冷启动还能再试；有任一候选回了业务响应
        // （或成功）才记今日已试，防同日反复打候选。
        await ensureDevice()
        let candidates = [
            "/luna/pc/me/checkin", "/luna/pc/me/sign_in",
            "/luna/pc/me/sign", "/luna/pc/checkin",
            "/luna/pc/me/task/checkin", "/luna/pc/me/vip/checkin",
            "/luna/pc/me/daily/checkin", "/luna/pc/me/reward/claim",
            "/luna/pc/me/daily/reward",
        ]
        let body = Data("{}".utf8)
        var sawResponse = false
        for (index, path) in candidates.enumerated() {
            do {
                let resp = try await http(
                    method: "POST",
                    url: Self.apiBase + path + "?" + pcQuery(),
                    headers: pcPostHeaders(body: body),
                    body: body, cookie: cookie)
                sawResponse = true
                let code = businessCode(resp.json)
                let message = resp.json.map {
                    businessMessage($0)
                } ?? ""
                noteAuthProbe(
                    "checkin step=\(index + 1) path=\(path)"
                    + " http=\(resp.http) code=\(code)")
                if code == 1000016 {
                    defaults.set(
                        today, forKey: "juhe.sq.checkinDay")
                    markExpired()
                    return
                }
                if code == 7 || code == 2046 {
                    defaults.set(
                        today, forKey: "juhe.sq.checkinDay")
                    noteAuthProbe(
                        "checkin stop code=\(code)")
                    return
                }
                let lowered = message.lowercased()
                let explicit = explicitBusinessCode(resp.json)
                if (200..<300).contains(resp.http),
                   explicit == 0
                    || lowered.contains("已签")
                    || lowered.contains("已领")
                    || lowered.contains("已打卡") {
                    defaults.set(
                        today, forKey: "juhe.sq.checkinDay")
                    defaults.set(
                        today, forKey: "juhe.sq.checkinSuccessDay")
                    noteAuthProbe("checkin success path=\(path)")
                    return
                }
            } catch {
                noteAuthProbe(
                    "checkin step=\(index + 1) path=\(path) error")
            }
        }
        if sawResponse {
            defaults.set(today, forKey: "juhe.sq.checkinDay")
        }
        noteAuthProbe("checkin all candidates failed")
    }

    // MARK: - 搜索 / 推荐

    func search(
        keyword: String, session: MusicSession?
    ) async throws -> [Song] {
        try await searchPage(
            keyword: keyword, cursor: 0, session: session)
    }

    /// 搜索全量：cursor 数字偏移步进（响应侧游标未
    /// 实证，空页/短页收口；上限 10 页防失控）。
    func searchAll(
        keyword: String, session: MusicSession?
    ) async throws -> [Song] {
        var collected: [Song] = []
        var seen = Set<String>()
        for page in 0..<10 {
            let songs = try await searchPage(
                keyword: keyword, cursor: page * 20,
                session: session)
            for song in songs where !seen.contains(song.id) {
                seen.insert(song.id)
                collected.append(song)
            }
            if songs.count < 20 { break }
        }
        return collected
    }

    /// v152 汽水搜索再攻（v151 app 全参数程真机仍
    /// 无结果，用户 09:03 报）。
    /// 逐项对拍（出处见回报对拍表）：
    /// - 安卓 bridge.soda SodaApi.searchTracksOnce
    ///   （本机 apk-work/juhe-phone/v14q/soda-src，
    ///   V18.61 真机 pc-web 空体后定版三程）：
    ///   pc-web→pc-app→android 极简参数，全部
    ///   headers(UA,cookie) 平头（UA+Accept+Cookie，
    ///   无 x-luna、无 Content-Type），android 程
    ///   UA 为 com.luna.music/100198030 (Linux; U;
    ///   Android 15; Build/AP3A.240905.015)、参数仅
    ///   q/cursor/count/search_id/search_method/
    ///   aid/app_name/device_platform/version_name/
    ///   version_code/channel/package/device_id/iid，
    ///   device/iid 与 iOS 同为桌面 device_register
    ///   持久化值。iOS v151 从未发过这一形。
    /// - qishui-api（MIT）qishuiClient.js
    ///   pcSearchParams/searchMixed：PC 搜索另有
    ///   /luna/pc/search/mixed 端点（iOS 从未发过），
    ///   参数组为 3.0.0/30000000/Windows 11、无
    ///   count、search_id 可空，头为 LunaPC/3.0.0
    ///   UA + Content-Type（可选 x-helios/x-medusa
    ///   签名，iOS 无签名器不伪造）。
    /// - music-lib（AGPL，只看协议事实）：安卓全
    ///   参数程 UA 含 zh_CN_#Hans（v151 漏 _#Hans）、
    ///   cdid/device/iid 为同一真实设备三件套且
    ///   luna_register_time 为固定过去时刻（v151
    ///   cdid 每程新 UUID、register_time=当前时刻，
    ///   等于每次搜索都是刚注册的新设备）；PC web
    ///   UA 为 Chrome/134（v151 用 120）；安卓程头
    ///   只有 UA+content-type（无 Accept）。
    /// - mygo-music-soda（MIT）现行版无搜索实现，
    ///   v151 注释所称 mygo catalog-core 安卓搜索
    ///   口径在现行仓无此物，注释出处更正为
    ///   music-lib 协议事实。
    /// - 本机匿名探针（自有注册设备、无 cookie、
    ///   机房 IP，2026-12-16）：track 各程全
    ///   http=200 len=0 ct=application/json cl=0；
    ///   mixed 各程回 JSON extra.empty_search=1
    ///   （len=133）——mixed 能进搜索逻辑、被设备
    ///   维度拦，track 空体是签名门形状。匿名/
    ///   机房 IP 不能定音真机带 cookie 结果，
    ///   只证明端点形状与拦法分工。
    /// v153 原生签名路调研结论（2026-12-16 查
    /// GitHub）：真签名 x-helios/x-medusa 在 iOS
    /// 内无独立实现——汽水系开源（music-lib/
    /// libresoda AGPL、qishui-api MIT、Halcyon/
    /// HotDownloader Apache-2.0、mygo-music-qishui、
    /// Folia）全部靠官方桌面端原生组件
    /// bdms.node/metasecml 逐请求生成（签名与
    /// URL+body 绑定、静态头不可复用），或远程
    /// 签名服务；该组件为官方闭源二进制、不可
    /// 再分发、iOS 无等效环境。抖音六神纯算法
    /// （yasminefolo/reverse-engineering-is-over，
    /// 无许可证）是抖音安卓 v38.1、需设备/会话
    /// 常量且 aid 不符；armxe/tiktok-api（无
    /// 许可证）只有 TikTok 四神、无 helios/
    /// medusa；a_bogus 是抖音 Web 签名，无证据
    /// Luna 搜索认它（libresoda 实测 web 端带
    /// a_bogus 结果不变）。故不伪造签名，改带
    /// 四种此前从未发过的协议形状同包探针：
    /// - halcyon-web：Halcyon（Apache-2.0）声称
    ///   2026-11 实测「登录后解锁 PC 搜索」形：
    ///   pc 3.0 参数组只加 q/cursor/search_method
    ///   （无 count/search_id/debug 三件）+ 浏览
    ///   器 UA + cookie。v152 pc30 是 LunaPC UA
    ///   且带空 search_id/debug，未发过此形。
    /// - pc-all-luna：现行综合搜索端点
    ///   /luna/pc/search/all（libresoda 协议事实：
    ///   2026-11 起综合搜索迁此，带签名才回完整
    ///   result_groups）+ pcQuery + x-luna 三头
    ///   （搜索此前从未带 x-luna 头，收藏/推荐
    ///   正常路都带）。
    /// - all-android8478：/luna/search/all +
    ///   安卓极简参数但 aid=8478（libresoda 安卓
    ///   参数 aid 为 8478；v152 安卓各程 aid 全
    ///   是 PC 的 386088，aid 与 package 不符）。
    /// - app8478：安卓全参数组 aid 改 8478 其余
    ///   同 app-full。
    /// 本机匿名探针（无 cookie、2026-12-16）：
    /// pc-all-luna/all-android8478 回
    /// empty_search=1（进搜索逻辑、设备维度拦），
    /// halcyon-web/track-android8478 空体（签名
    /// 门形状）；匿名不能定音真机带 cookie。
    /// 程序（带 cookie 优先，胜程记忆置首）：
    /// halcyon-web → pc-all-luna →
    /// all-android8478 → app8478 → mixed-pc →
    /// android-min → app-full → mixed-android →
    /// pc30 → web(Chrome134) → pc-app 平头 →
    /// beta-mixed →（有 cookie 时）
    /// android-min-guest → mixed-pc-guest。
    /// 无 cookie 时前段本就是 guest，不重复发。
    /// 全灭仍抛 lastError，搜索列提示与严格
    /// 匹配兜底不变。
    /// 真值表（逐程）：
    /// | 程结果 | outcome | 去向 |
    /// | 出歌>0 | ok | 回歌、记胜程；带 cookie
    ///   成功清过期标 |
    /// | 1000016 且带 cookie | expired-continue |
    ///   标过期、记 lastError、下一程 |
    /// | extra.empty_search=真 | empty-search-next |
    ///   服务端拦设备、非真空，记错、下一程 |
    /// | 2xx+显式码0/200+有 result_groups+出歌0 |
    ///   empty-ok-next（末程 empty-ok-true） |
    ///   记真空证据、续查兜底；全程无歌但有真空
    ///   证据回 []（empty-ok-fallback），不抛错 |
    /// | 2xx+出歌0 但无显式码或无 result_groups |
    ///   empty-shell-next | 空壳不算真空、下一程 |
    /// | 空体 len=0/不可解析/业务失败 |
    ///   fail-next | 记 lastError、下一程；探针带
    ///   ct/cl/sc 响应头形状判拦设备 vs 截断 |
    /// | 网络错 | error-next | 记 lastError、下一程 |
    /// | 取消 | cancel | 立即抛、不换程 |
    /// 全程失败且无真空证据抛 lastError。探针每程
    /// 一段 search/<route> http/code/len/parse/
    /// count/keys/cookie/dev/outcome（空体加
    /// ct/cl/sc）。
    /// v154 本机签名程（用户问「iPhone 本机行不
    /// 行」，父级定版攻此路）：十四程全灭定音原生
    /// HTTP 无签名无路，但登录已实证隐藏 WKWebView
    /// 跑官方 sdk-glue、bdms 钩 /passport 后确认步
    /// 过关。本程同法：隐藏 WKWebView（挂 key
    /// window、全尺寸、alpha 0.01 不吃触摸，与登录
    /// 页同形）加载自备 HTML（baseURL
    /// api.qishui.com，同源无 CORS），动态加载官方
    /// sdk-glue 1.0.0.36 → _SdkGlueInit（self
    /// aid/pageId 同登录 + bdms paths
    /// ['/luna','/passport']，登录只钩 /passport，
    /// 加 /luna 是本版实验点）→ 等 bdms.init 就绪
    /// → ttwid check/register（同登录口径，失败
    /// 不阻断）→ 页面上下文 fetch 搜索端点，让
    /// bdms 钩子自动给请求签名。会话 cookie 先注入
    /// WKHTTPCookieStore（.qishui.com），fetch
    /// credentials=include；无会话时清 store 内
    /// 会话 cookie 防旧登录残留冒充游客。响应文本
    /// 回 Swift 走与原生程完全相同的分类/解析/
    /// 胜程记忆。页面常驻复用（warm），翻页/复搜
    /// 不重跑初始化；超时/内容进程死则拆页重建。
    /// 四形置于程链首位（胜程在块内优先）：
    /// sign-web-all（/luna/pc/search/all +
    /// pcQuery + x-luna）→ sign-web-mixed
    /// （/luna/pc/search/mixed + pcQuery，empty_
    /// search 是设备维度拦、浏览器指纹最可能清）
    /// → sign-web-track（web 参数形）→
    /// sign-web-pc（pc 参数形 + x-luna）。其后原
    /// 十四程顺序/形状/提示/兜底全不变。
    /// 仍是假设：bdms Web 签名（msToken/a_bogus
    /// 类）是否被 Luna 搜索认——v153 笔记 a_bogus
    /// 手工带参实测不变，但 bdms 全量指纹+钩子
    /// 签名从未在本机发过。探针定音：init 段记
    /// ready 耗时/zt/bd/ttwid 码/bdms 键名/可见
    /// cookie 名（只名不值）；每形段记 rt（resource
    /// timing 是否抓到该 fetch 的最终 URL，不包装
    /// fetch、bdms 环境与登录页同等干净）与 sign=
    /// 最终 URL 实际出现的签名参数名（msToken/
    /// a_bogus/X-Bogus/_signature/ms_token，只名
    /// 不值）+ ckinj 注入数。rt=1 sign=none =
    /// bdms 没给 /luna 加签名参；rt=0 = timing
    /// 没抓到、sign 不可判（看 outcome 本身）；
    /// sign 有名仍 empty/空体 = Luna 不认 Web
    /// 签名；outcome=ok = 本机签名通。
    /// 真值表（sign-web 门，逐行核）：
    /// | 胜程 sign-web* | 冷却 | cookie 有无同上次 | 去向 |
    /// | 是 | 任意 | 任意 | 跑（已实证通路） |
    /// | 否 | 无/已过期 | 任意 | 跑 |
    /// | 否 | 冷却中 | 同 | 跳过四形，探针
    ///   search/sign-web outcome=skip-cooldown，
    ///   原生程照常（胜程置首） |
    /// | 否 | 冷却中 | 不同（登录态变了） | 跑 |
    /// 真值表（冷却设置，四形跑完时判定）：
    /// | 四形结果 | 冷却 |
    /// | 任一 ok（提前回歌） | 清除 |
    /// | 有响应回、无 ok、无真空证据、无 1000016 |
    ///   置 10 分钟（签名被拒是确定性结果，翻页/
    ///   复搜不重复付初始化+四 fetch 延迟） |
    /// | 有真空证据（empty-ok-*） | 不置（通路活着，
    ///   只是该词无结果） |
    /// | 有 1000016 | 不置（重登后须立刻重试） |
    /// | 全抛错（初始化/网络） | 不置（瞬态；
    ///   runner 内 60 秒初始化失败缓存防连撞） |
    /// 真值表（单形抛错）：初始化/超时/JS 异常抛错
    /// → 该形 outcome=error-next err=-71xx，余下
    /// sign-web 形 outcome=skip-web-dead 不再逐形
    /// 重撞同一死页，原生程照常；取消 →
    /// outcome=cancel 立即抛（同原生程）。
    /// err 码：-7101 sdk-glue 加载失败、-7102
    /// bdms 就绪超时、-7103 页面 fetch 异常、
    /// -7104 fetch 超时拆页、-7105 无 key window
    /// 挂不了页、-7106 _SdkGlueInit 缺失/抛错。
    private struct SearchRoute {
        var name: String
        var url: String
        var headers: [String: String]
        var cookie: String?
        var web: Bool = false
    }

    private var lastSearchRouteName: String {
        get { defaults.string(forKey: "juhe.sq.searchRoute") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.sq.searchRoute") }
    }

    // v154 sign-web 冷却（仅内存：重启 App 立刻可
    // 重试，验收不被持久冷却挡；真值表见上）。
    private var signWebCooldownUntil: Date?
    private var signWebCooldownCookie = false

    private func signWebShouldSkip(cookiePresent: Bool) -> Bool {
        if lastSearchRouteName.hasPrefix("sign-web") {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        guard let until = signWebCooldownUntil,
              until > Date(),
              signWebCooldownCookie == cookiePresent
        else { return false }
        return true
    }

    private func noteSignWebRejected(cookiePresent: Bool) {
        lock.lock()
        signWebCooldownUntil = Date().addingTimeInterval(600)
        signWebCooldownCookie = cookiePresent
        lock.unlock()
    }

    private func clearSignWebCooldown() {
        lock.lock()
        signWebCooldownUntil = nil
        lock.unlock()
    }

    private func searchPage(
        keyword: String, cursor: Int, session: MusicSession?
    ) async throws -> [Song] {
        await ensureDevice()
        let searchID = UUID().uuidString.lowercased()
        let baseQuery = "q=" + Self.urlEncode(keyword)
            + "&cursor=\(cursor)&count=20&search_id=" + searchID
            + "&search_method=input&debug_params=&from_search_id="
            + "&search_scene="
        let cookie = cookie(of: session)
        let minQuery = androidMinSearchQuery(
            keyword: keyword, cursor: cursor,
            searchID: searchID)
        // v153：安卓 aid=8478 变体（见上注释）。
        let minQuery8478 = androidMinSearchQuery(
            keyword: keyword, cursor: cursor,
            searchID: searchID, aid: "8478")
        let fullQuery = androidSearchQuery(
            keyword: keyword, cursor: cursor)
        let fullQuery8478 = androidSearchQuery(
            keyword: keyword, cursor: cursor, aid: "8478")
        // 安卓平头：UA+Accept(+Cookie)，无 x-luna、
        // 无 Content-Type（SodaApi.headers 同形）。
        func plain(_ ua: String) -> [String: String] {
            ["User-Agent": ua, "Accept": "application/json",
             "Accept-Encoding": "gzip, deflate"]
        }
        // music-lib 安卓全参数程头：UA+content-type
        // （无 Accept）；Accept-Encoding 保留
        // gzip/deflate 防 br（v143 口径）。
        let fullHeaders: [String: String] = [
            "User-Agent": Self.uaAndroidApp,
            "Accept-Encoding": "gzip, deflate",
            "Content-Type":
                "application/json; charset=UTF-8",
        ]
        // qishui-api pcHeaders：旧 UA + Content-Type。
        let pc30Headers: [String: String] = [
            "User-Agent": Self.uaPCOld,
            "Accept-Encoding": "gzip, deflate",
            "Content-Type":
                "application/json; charset=utf-8",
        ]
        // v153 pc-all-luna 头：LunaPC UA + x-luna
        // 三头（Is-Local-User=0，libresoda 签名
        // 搜索同形；只差 helios/medusa 本身）。
        var lunaHeaders = pcGetHeaders()
        lunaHeaders["X-Luna-Is-Local-User"] = "0"
        // v154 sign-web 头：fetch 禁设 User-Agent/
        // Cookie/Accept-Encoding（浏览器自带 Safari
        // UA + 注入的 cookie），只给 Accept 与
        // x-luna 自定义头（同源无预检问题）。
        let webLunaHeaders: [String: String] = [
            "Accept": "application/json",
            "X-Luna-Background-Type": "foreground",
            "X-Luna-Is-Background-Req": "0",
            "X-Luna-Is-Local-User": "0",
        ]
        let webPlainHeaders = ["Accept": "application/json"]
        var webRoutes: [SearchRoute] = [
            SearchRoute(
                name: "sign-web-all",
                url: Self.apiBase + "/luna/pc/search/all?"
                    + baseQuery + "&" + pcQuery(),
                headers: webLunaHeaders, cookie: cookie,
                web: true),
            SearchRoute(
                name: "sign-web-mixed",
                url: Self.apiBase + "/luna/pc/search/mixed?"
                    + baseQuery + "&" + pcQuery(),
                headers: webPlainHeaders, cookie: cookie,
                web: true),
            SearchRoute(
                name: "sign-web-track",
                url: Self.apiBase + "/luna/pc/search/track?"
                    + baseQuery
                    + "&aid=386088&device_platform=web"
                    + "&channel=pc_web",
                headers: webPlainHeaders, cookie: cookie,
                web: true),
            SearchRoute(
                name: "sign-web-pc",
                url: Self.apiBase + "/luna/pc/search/track?"
                    + baseQuery + "&" + pcQuery(),
                headers: webLunaHeaders, cookie: cookie,
                web: true),
        ]
        var routes: [SearchRoute] = [
            SearchRoute(
                name: "halcyon-web",
                url: Self.apiBase + "/luna/pc/search/track?"
                    + halcyonSearchQuery(
                        keyword: keyword, cursor: cursor),
                headers: plain(Self.uaBrowser),
                cookie: cookie),
            SearchRoute(
                name: "pc-all-luna",
                url: Self.apiBase + "/luna/pc/search/all?"
                    + baseQuery + "&" + pcQuery(),
                headers: lunaHeaders, cookie: cookie),
            SearchRoute(
                name: "all-android8478",
                url: Self.apiBase + "/luna/search/all?"
                    + minQuery8478,
                headers: plain(Self.uaAndroidMin),
                cookie: cookie),
            SearchRoute(
                name: "app8478",
                url: Self.apiBase + "/luna/search/track?"
                    + fullQuery8478,
                headers: fullHeaders, cookie: cookie),
            SearchRoute(
                name: "mixed-pc",
                url: Self.apiBase + "/luna/pc/search/mixed?"
                    + baseQuery + "&" + pcQuery(),
                headers: plain(Self.uaPC), cookie: cookie),
            SearchRoute(
                name: "android-min",
                url: Self.apiBase + "/luna/search/track?"
                    + minQuery,
                headers: plain(Self.uaAndroidMin),
                cookie: cookie),
            SearchRoute(
                name: "app-full",
                url: Self.apiBase + "/luna/search/track?"
                    + fullQuery,
                headers: fullHeaders, cookie: cookie),
            SearchRoute(
                name: "mixed-android",
                url: Self.apiBase + "/luna/search/mixed?"
                    + minQuery,
                headers: plain(Self.uaAndroidMin),
                cookie: cookie),
            SearchRoute(
                name: "pc30",
                url: Self.apiBase + "/luna/pc/search/track?"
                    + pc30SearchQuery(
                        keyword: keyword, cursor: cursor),
                headers: pc30Headers, cookie: cookie),
            SearchRoute(
                name: "web",
                url: Self.apiBase + "/luna/pc/search/track?"
                    + baseQuery
                    + "&aid=386088&device_platform=web"
                    + "&channel=pc_web",
                headers: plain(Self.uaBrowser134),
                cookie: cookie),
            SearchRoute(
                name: "pc-app",
                url: Self.apiBase + "/luna/pc/search/track?"
                    + baseQuery + "&" + pcQuery(),
                headers: plain(Self.uaPC), cookie: cookie),
            SearchRoute(
                name: "beta-mixed",
                url: Self.betaBase + "/luna/search/mixed?"
                    + minQuery,
                headers: plain(Self.uaAndroid),
                cookie: cookie),
        ]
        if cookie != nil {
            routes.append(SearchRoute(
                name: "android-min-guest",
                url: Self.apiBase + "/luna/search/track?"
                    + minQuery,
                headers: plain(Self.uaAndroidMin),
                cookie: nil))
            routes.append(SearchRoute(
                name: "mixed-pc-guest",
                url: Self.apiBase + "/luna/pc/search/mixed?"
                    + baseQuery + "&" + pcQuery(),
                headers: plain(Self.uaPC), cookie: nil))
        }
        // 胜程置首（块内）：sign-web 块恒在程链首位，
        // 胜程是 sign-web 形则该形块内置首，是原生程
        // 则原生块内置首（sign-web 冷却跳过时即全链
        // 首位）；分页/复搜不逐程重撞死程。
        let winner = lastSearchRouteName
        func winnerFirst(_ block: inout [SearchRoute]) {
            if !winner.isEmpty,
               let index = block.firstIndex(
                   where: { $0.name == winner }), index > 0 {
                let route = block.remove(at: index)
                block.insert(route, at: 0)
            }
        }
        winnerFirst(&webRoutes)
        winnerFirst(&routes)
        // v154 冷却门（真值表见上）：跳过时只留一
        // 段探针，原生程照常。
        if signWebShouldSkip(cookiePresent: cookie != nil) {
            // 翻页不重复刷 skip 段，首面一段定音。
            if cursor == 0 {
                noteAuthProbe(
                    "search/sign-web cookie="
                    + "\(cookie != nil ? 1 : 0) "
                    + "outcome=skip-cooldown")
            }
            webRoutes = []
        }
        routes = webRoutes + routes
        let devFlag = deviceID.isEmpty ? 0 : 1
        var lastError: Error?
        var sawTrueEmpty = false
        // v154 sign-web 块状态（冷却真值表见上）：
        // webDead=某形抛错后余形跳过；webCompleted=
        // 至少一形拿到 HTTP 响应；webTrueEmpty/
        // webExpired 出现则不置冷却。
        let webCount = routes.filter { $0.web }.count
        var webDead = false
        var webCompleted = false
        var webTrueEmpty = false
        var webExpired = false
        func settleSignWebCooldown(webOk: Bool) {
            guard webCount > 0 else { return }
            if webOk {
                clearSignWebCooldown()
            } else if webCompleted, !webTrueEmpty,
                      !webExpired {
                noteSignWebRejected(
                    cookiePresent: cookie != nil)
            }
        }
        for (routeIndex, route) in routes.enumerated() {
            let hasCookie = route.cookie != nil
            if route.web, webDead {
                noteAuthProbe(
                    "search/\(route.name) cookie="
                    + "\(hasCookie ? 1 : 0) dev=\(devFlag) "
                    + "outcome=skip-web-dead")
                continue
            }
            do {
                let resp: Resp
                if route.web {
                    resp = try await webSearchResp(route)
                    if resp.http > 0 { webCompleted = true }
                } else {
                    resp = try await http(
                        method: "GET", url: route.url,
                        headers: route.headers, body: nil,
                        cookie: route.cookie)
                }
                let songs = Self.parseSearchSongs(resp.json)
                func probe(_ outcome: String) {
                    var extra = "cookie=\(hasCookie ? 1 : 0) "
                        + "dev=\(devFlag) "
                        + "outcome=\(outcome)"
                    if resp.bodyLen == 0 {
                        extra += " ct="
                            + Self.headerShape(resp.contentType)
                            + " cl=\(resp.contentLength)"
                            + " sc=\(resp.setCookies.count)"
                    }
                    if !resp.signNote.isEmpty {
                        extra += " " + resp.signNote
                    }
                    probeResp(
                        "search/\(route.name)", resp,
                        count: songs.count, keys: true,
                        extra: extra)
                }
                if let json = resp.json,
                   businessCode(json) == 1000016, hasCookie {
                    if route.web { webExpired = true }
                    probe("expired-continue")
                    markExpired()
                    lastError = SodaFailure(
                        code: 1000016,
                        message: "汽水音乐登录已过期，请重新登录")
                    continue
                }
                if !songs.isEmpty {
                    probe("ok")
                    settleSignWebCooldown(webOk: route.web)
                    lastSearchRouteName = route.name
                    if hasCookie, expiredFlag {
                        clearExpiredFlag()
                    }
                    return songs
                }
                if Self.isEmptySearch(resp.json) {
                    probe("empty-search-next")
                    lastError = SodaFailure(
                        code: businessCode(resp.json),
                        message: "汽水音乐搜索被服务端拦截"
                            + "（empty_search）")
                    continue
                }
                // 真空须显式业务码 0/200 + result_groups
                // 结构证据双齐（v152 收紧：无码+有
                // groups 不再算真空，防拦设备空壳误判
                // 无结果而不再换程）。
                let explicit = explicitBusinessCode(resp.json)
                let codeOk = explicit == 0 || explicit == 200
                if resp.json != nil,
                   (200..<300).contains(resp.http), codeOk,
                   Self.hasResultGroups(resp.json) {
                    sawTrueEmpty = true
                    if route.web { webTrueEmpty = true }
                    if routeIndex == routes.count - 1 {
                        probe("empty-ok-true")
                        settleSignWebCooldown(webOk: false)
                        return []
                    }
                    probe("empty-ok-next")
                    continue
                }
                if resp.json != nil,
                   (200..<300).contains(resp.http) {
                    probe("empty-shell-next")
                    lastError = SodaFailure(
                        code: businessCode(resp.json),
                        message: "汽水音乐搜索返回空壳"
                            + "（\(route.name)）")
                    continue
                }
                probe("fail-next")
                lastError = SodaFailure(
                    code: businessCode(resp.json),
                    message: "汽水音乐搜索失败（HTTP \(resp.http)"
                        + " len=\(resp.bodyLen)"
                        + " parse=\(resp.parseNote)）")
            } catch {
                if error is CancellationError {
                    noteAuthProbe(
                        "search/\(route.name) outcome=cancel")
                    throw error
                }
                if route.web { webDead = true }
                lastError = error
                noteAuthProbe(
                    "search/\(route.name) cookie="
                    + "\(hasCookie ? 1 : 0) dev=\(devFlag) "
                    + "outcome=error-next "
                    + "err=\(probeErrorCode(error))")
            }
        }
        settleSignWebCooldown(webOk: false)
        if sawTrueEmpty {
            noteAuthProbe("search outcome=empty-ok-fallback")
            return []
        }
        throw lastError ?? SodaFailure(
            code: 0, message: "汽水音乐搜索失败")
    }

    /// v154 sign-web 单形执行：runner 在 bdms 页面
    /// 上下文 fetch，响应文本按原生程同口径解析成
    /// Resp（分类/探针/胜程全复用 searchPage 循环）。
    /// fresh 初始化探针段先于该形结果段落链；页面
    /// 内轮换的会话 cookie 合并回存量会话（同原生
    /// Set-Cookie 口径）。抛错码 -71xx 见上真值表。
    private func webSearchResp(
        _ route: SearchRoute
    ) async throws -> Resp {
        let result: SodaWebSearchResult
        do {
            result = try await SodaWebSearchRunner.shared
                .fetch(
                    url: route.url, headers: route.headers,
                    cookie: route.cookie,
                    sessionCookieNames: Self.sessionCookieNames)
        } catch let error as SodaFailure
            where error.code == -7103 || error.code == -7104 {
            // 初始化已就绪、死在 fetch 本身，与初始化
            // 失败（-7101/-7102/-7106）分开定音。
            noteAuthProbe(
                "search/sign-web page=ready "
                + "outcome=fetch-fail err=\(error.code)")
            throw error
        }
        if let initNote = result.initNote {
            noteAuthProbe("search/sign-web " + initNote)
        }
        if !result.rotatedCookies.isEmpty {
            mergeSessionCookies(result.rotatedCookies)
        }
        let data = Data(result.text.utf8)
        let (json, parseNote) = Self.parseJSONBody(
            data, encoding: "")
        return Resp(
            http: result.status, json: json, setCookies: [],
            bodyLen: data.count, parseNote: parseNote,
            contentType: result.contentType.lowercased(),
            contentLength: -1,
            signNote: result.signNote
                + " ckinj=\(result.injectedCookies)")
    }

    /// 响应头形状探针形：只留类型 token 字符、
    /// 封顶 40，空记 "-"（不记头值内容以外信息）。
    static func headerShape(_ value: String) -> String {
        let allowed = Set(
            "abcdefghijklmnopqrstuvwxyz0123456789/;=.+-")
        let cleaned = String(
            value.lowercased().filter { allowed.contains($0) }
                .prefix(40))
        return cleaned.isEmpty ? "-" : cleaned
    }

    private static let uaBrowser134 =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/134.0.0.0 Safari/537.36"
    /// 安卓 bridge.soda android 程 UA 原形。
    private static let uaAndroidMin =
        "com.luna.music/100198030 (Linux; U; "
        + "Android 15; Build/AP3A.240905.015)"
    /// music-lib 安卓全参数程 UA 原形（含
    /// zh_CN_#Hans，v151 漏写已补）。
    private static let uaAndroidApp =
        "com.luna.music/100198030 (Linux; U; Android 15; "
        + "zh_CN_#Hans; ABR-AL80; Build/V417IR;"
        + "tt-ok/3.12.13.19)"

    /// 安卓极简搜索参数组（bridge.soda
    /// searchTracksOnce android 程逐项同形，
    /// 参数序同安卓拼接序）。
    private func androidMinSearchQuery(
        keyword: String, cursor: Int, searchID: String,
        aid: String = "386088"
    ) -> String {
        "q=" + Self.urlEncode(keyword)
            + "&cursor=\(cursor)&count=20&search_id="
            + searchID
            + "&search_method=input&aid=" + aid
            + "&app_name=luna&device_platform=android"
            + "&version_name=19.8.0"
            + "&version_code=100198030"
            + "&channel=xiaomi_8478_64"
            + "&package=com.luna.music"
            + "&device_id=" + Self.urlEncode(deviceID)
            + "&iid=" + Self.urlEncode(installID)
    }

    /// qishui-api pcSearchParams 同形（3.0.0 组、
    /// 无 count、search_id 空）；device/iid/fp 用
    /// 自有注册值（qishui-api 默认随机 16 位数字、
    /// 每进程一换，不抄其随机口径）。
    private func pc30SearchQuery(
        keyword: String, cursor: Int
    ) -> String {
        "aid=386088&app_name=luna_pc&region=cn"
            + "&geo_region=cn&os_region=cn&sim_region="
            + "&device_id=" + Self.urlEncode(deviceID)
            + "&cdid=&iid=" + Self.urlEncode(installID)
            + "&version_name=3.0.0&version_code=30000000"
            + "&channel=official&build_mode=master"
            + "&network_carrier=&ac=wifi"
            + "&tz_name=Asia%2FShanghai&resolution="
            + "&device_platform=windows&device_type=Windows"
            + "&os_version=Windows%2011"
            + "&fp=" + Self.urlEncode(deviceID)
            + "&q=" + Self.urlEncode(keyword)
            + "&cursor=\(cursor)&search_id="
            + "&search_method=input&debug_params="
            + "&from_search_id=&search_scene="
    }

    /// v153 Halcyon（Apache-2.0）PC 搜索形：
    /// pc 3.0 参数组只加 q/cursor/search_method，
    /// 无 count/search_id/debug/from/scene；
    /// device/iid/fp 用自有注册值，独立实现。
    private func halcyonSearchQuery(
        keyword: String, cursor: Int
    ) -> String {
        "aid=386088&app_name=luna_pc&region=cn"
            + "&geo_region=cn&os_region=cn&sim_region="
            + "&device_id=" + Self.urlEncode(deviceID)
            + "&cdid=&iid=" + Self.urlEncode(installID)
            + "&version_name=3.0.0&version_code=30000000"
            + "&channel=official&build_mode=master"
            + "&network_carrier=&ac=wifi"
            + "&tz_name=Asia%2FShanghai&resolution="
            + "&device_platform=windows&device_type=Windows"
            + "&os_version=Windows%2011"
            + "&fp=" + Self.urlEncode(deviceID)
            + "&q=" + Self.urlEncode(keyword)
            + "&cursor=\(cursor)&search_method=input"
    }

    /// 安卓全参数程的持久化设备身份：cdid 与
    /// luna_register_time 首次生成后落盘复用，
    /// 不再每程新 UUID/当前时刻（v151 病灶：
    /// 每次搜索都是刚注册的新设备）。
    private var androidCDID: String {
        if let saved = defaults.string(
            forKey: "juhe.sq.androidCdid"), !saved.isEmpty {
            return saved
        }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: "juhe.sq.androidCdid")
        return created
    }

    private var androidRegisterTime: Int64 {
        let saved = defaults.object(
            forKey: "juhe.sq.androidRegisterTime") as? NSNumber
        if let saved, saved.int64Value > 0 {
            return saved.int64Value
        }
        let created = Int64(Date().timeIntervalSince1970)
        defaults.set(
            NSNumber(value: created),
            forKey: "juhe.sq.androidRegisterTime")
        return created
    }

    /// App 端全参数搜索组（music-lib 安卓兜底
    /// sodaAndroidSearchParams 协议事实，AGPL
    /// 只看不抄、独立实现）：参数按 key 排序后
    /// 编码（同 Go url.Values.Encode 线形）；
    /// device_id/iid 自有注册值（不抄开源硬编码
    /// 设备三件套），cdid/register_time 持久化
    /// 复用（v152）；diversion_* 为抓包原值
    /// （已含 % 编码，再编码一次与开源线形一致）。
    private func androidSearchQuery(
        keyword: String, cursor: Int,
        aid: String = "386088"
    ) -> String {
        let now = Date().timeIntervalSince1970
        let pairs: [(String, String)] = [
            ("_rticket", "\(Int64(now * 1000))"),
            ("ac", "wifi"),
            ("aid", aid),
            ("android_device_type", "default"),
            ("app_name", "luna"),
            ("battery", "0.99"),
            ("brightness", "0.08"),
            ("cdid", androidCDID),
            ("channel", "xiaomi_8478_64"),
            ("charge", "0"),
            ("count", "20"),
            ("cursor", "\(cursor)"),
            ("device_brand", "HUAWEI"),
            ("device_id", deviceID),
            ("device_model", "ABR-AL80"),
            ("device_platform", "android"),
            ("device_type", "ABR-AL80"),
            ("diversion_category_level_one",
             "%E5%8E%82%E5%95%86%E5%95%86%E5%BA%97"
                + "-%E8%87%AA%E7%84%B6"),
            ("diversion_category_level_two",
             "Xiaomi%E5%95%86%E5%BA%97-%E8%87%AA%E7%84%B6"),
            ("diversion_channel_name", "xiaomi_8478_64"),
            ("dpi", "480"),
            ("font_size", "1.00"),
            ("hybrid_version_code", "100198030"),
            ("iid", installID),
            ("is_car_play", "0"),
            ("is_teen_mode", "0"),
            ("language", "zh"),
            ("luna_apk_type", "normal_apk"),
            ("luna_first_launch_apk_type", "normal_apk"),
            ("luna_register_time", "\(androidRegisterTime)"),
            ("manifest_version_code", "100198030"),
            ("need_personal_recommend", "1"),
            ("network_speed", "10156"),
            ("os", "android"),
            ("os_api", "35"),
            ("os_version", "15"),
            ("output_device_type", "Phone"),
            ("package", "com.luna.music"),
            ("q", keyword),
            ("resolution", "1080*1920"),
            ("save_power", "0"),
            ("sim_region", "cn"),
            ("ssmix", "a"),
            ("tz_name", "Asia/Shanghai"),
            ("tz_offset", "28800"),
            ("update_version_code", "100198030"),
            ("version_code", "100198030"),
            ("version_name", "19.8.0"),
            ("volume", "1.00"),
        ]
        return pairs.sorted { $0.0 < $1.0 }
            .map { "\(Self.urlEncode($0.0))=\(Self.urlEncode($0.1))" }
            .joined(separator: "&")
    }

    /// empty_search 信封（顶层/data 内层 extra）：
    /// 服务端拦设备标记，不是真空结果。
    private static func isEmptySearch(
        _ json: [String: Any]?
    ) -> Bool {
        guard let json else { return false }
        let extras = [json["extra"] as? [String: Any],
                      (json["data"] as? [String: Any])?["extra"]
                        as? [String: Any]]
        for extra in extras {
            guard let extra else { continue }
            if (extra["empty_search"] as? Bool) == true
                || intValue(extra["empty_search"]) == 1 {
                return true
            }
        }
        return false
    }

    /// result_groups 存在（顶层/data 内层）才算
    /// 搜索真空证据；无此键的 code=0 是空壳。
    private static func hasResultGroups(
        _ json: [String: Any]?
    ) -> Bool {
        guard let json else { return false }
        if json["result_groups"] is [[String: Any]] {
            return true
        }
        if let data = json["data"] as? [String: Any],
           data["result_groups"] is [[String: Any]] {
            return true
        }
        return false
    }

    /// 搜索结果解析加宽：result_groups 顶层/data 内层，
    /// 组内 data/items/resources；仍空深挖
    /// parseMediaResourcesWithPath。
    private static func parseSearchSongs(
        _ json: [String: Any]?
    ) -> [Song] {
        guard let json else { return [] }
        var out: [Song] = []
        var seen = Set<String>()
        func collect(_ item: [String: Any]) {
            guard let track = extractTrack(item),
                  let song = trackToSong(track),
                  !seen.contains(song.id) else { return }
            seen.insert(song.id)
            out.append(song)
        }
        var groups = json["result_groups"] as? [[String: Any]] ?? []
        if groups.isEmpty,
           let data = json["data"] as? [String: Any] {
            groups = data["result_groups"] as? [[String: Any]] ?? []
        }
        for group in groups {
            for key in ["data", "items", "resources"] {
                for item in group[key] as? [[String: Any]] ?? [] {
                    collect(item)
                }
            }
        }
        if out.isEmpty {
            for song in parseMediaResourcesWithPath(json).songs
            where !seen.contains(song.id) {
                seen.insert(song.id)
                out.append(song)
            }
        }
        return out
    }

    /// 每日推荐等价路：feed/song-tab（需登录）。
    func dailySongs(session: MusicSession) async throws -> [Song] {
        let cookie = try requireCookie(session, "每日推荐")
        await ensureDevice()
        let body: [String: Any] = [
            "played_media": [Any](),
            "is_first_request": true,
            "is_did_first_request": false,
            "feed_counts": ["mix_session_count": 1],
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        let resp = try await http(
            method: "POST",
            url: Self.apiBase + "/luna/pc/feed/song-tab?"
                + pcQuery(),
            headers: pcPostHeaders(body: data), body: data,
            cookie: cookie)
        let json = try requireOk(resp, "每日推荐")
        let parsed = Self.parseMediaResourcesWithPath(json)
        let songs = parsed.songs
        noteAuthProbe(
            "daily ok count=\(songs.count) path=\(parsed.path)"
            + " len=\(resp.bodyLen)")
        return songs
    }

    struct RecommendedPlaylist {
        var id: String
        var title: String
        var subtitle: String?
    }

    /// 发现页推荐歌单；结果为空才兜底 discover/mix
    /// 每日频道（首路抛错不兜底，安卓同口径）。
    func recommendedPlaylists(
        session: MusicSession?
    ) async throws -> [RecommendedPlaylist] {
        await ensureDevice()
        let cookie = cookie(of: session)
        let body: [String: Any] = [
            "first_request": true,
            "pc_new_discover_request": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        let resp = try await http(
            method: "POST",
            url: Self.apiBase + "/luna/pc/discover?" + pcQuery(),
            headers: pcPostHeaders(body: data), body: data,
            cookie: cookie)
        // v149：首路抛错也走 mix 兜底（200 空体同形）。
        var out: [RecommendedPlaylist] = []
        do {
            let json = try requireOk(resp, "推荐歌单")
            out = Self.parseDiscoverBlocks(json)
        } catch {
            noteAuthProbe("reco discover fail fallback mix")
        }
        if out.isEmpty {
            let mixBody: [String: Any] = [
                "block_type": "discover_playlist_mix",
                "sub_channel_id": 0,
                "exposure_radio_list": [Any](),
            ]
            let mixData = try JSONSerialization.data(
                withJSONObject: mixBody)
            let mixResp = try await http(
                method: "POST",
                url: Self.apiBase + "/luna/pc/discover/mix?"
                    + pcQuery(),
                headers: pcPostHeaders(body: mixData), body: mixData,
                cookie: cookie)
            let mixJSON = try requireOk(mixResp, "推荐歌单")
            out = Self.parseDiscoverInner(
                mixJSON["inner_block"] as? [[String: Any]])
        }
        noteAuthProbe("reco ok count=\(out.count)")
        return out
    }

    private static func parseDiscoverBlocks(
        _ json: [String: Any]
    ) -> [RecommendedPlaylist] {
        var out: [RecommendedPlaylist] = []
        var seen = Set<String>()
        for block in json["blocks"] as? [[String: Any]] ?? []
        where (block["type"] as? String)
            == "discover_playlist_mix" {
            for item in parseDiscoverInner(
                block["inner_block"] as? [[String: Any]])
            where !seen.contains(item.id)
                && !item.title.isEmpty {
                seen.insert(item.id)
                out.append(item)
            }
        }
        return out
    }

    private static func parseDiscoverInner(
        _ inner: [[String: Any]]?
    ) -> [RecommendedPlaylist] {
        var out: [RecommendedPlaylist] = []
        var seen = Set<String>()
        for block in inner ?? [] {
            for resource in block["resources"]
                as? [[String: Any]] ?? [] {
                if (resource["type"] as? String) == "radio" {
                    continue
                }
                let entity = resource["entity"] as? [String: Any]
                var parsed: RecommendedPlaylist?
                if let playlist = entity?["playlist"]
                    as? [String: Any] {
                    let id = idString(playlist, "id")
                    if !id.isEmpty {
                        parsed = RecommendedPlaylist(
                            id: id,
                            title: firstNonEmpty(
                                playlist["title"] as? String,
                                playlist["public_title"] as? String,
                                playlist["name"] as? String),
                            subtitle: firstNonEmpty(
                                playlist["desc"] as? String,
                                playlist["description"] as? String))
                    }
                } else {
                    let resourceID = firstNonEmpty(
                        resource["resource_id"] as? String,
                        idString(resource, "resource_id"))
                    let style = resource["style"]
                        as? [String: Any]
                    if !resourceID.isEmpty, let style {
                        parsed = RecommendedPlaylist(
                            id: resourceID,
                            title: style["title"] as? String ?? "",
                            subtitle: style["desc"] as? String)
                    }
                }
                guard let parsed, !parsed.id.isEmpty,
                      !parsed.title.isEmpty,
                      !seen.contains(parsed.id) else { continue }
                seen.insert(parsed.id)
                out.append(parsed)
            }
        }
        return out
    }

    // MARK: - 曲目解析

    static func parseMediaResources(
        _ json: [String: Any]
    ) -> [Song] {
        parseMediaResourcesWithPath(json).songs
    }

    /// v143：歌曲数组容器链深搜。已知形状（music-lib
    /// fetchPlaylistDetail）：顶层 media_resources[]
    /// .entity.track_wrapper.track；但成功码/数组也
    /// 可能嵌在 data / playlist / data.playlist 等
    /// 内层（media_list/tracks/audios/items/list）。
    /// 深搜候选数组（深度 ≤6），逐数组试解析，
    /// 取出歌最多的一组并回路径（探针只记路径名）；
    /// 无候选数组出歌时深搜 track 对象兜底去重。
    static func parseMediaResourcesWithPath(
        _ json: [String: Any]
    ) -> (songs: [Song], path: String) {
        let arrayKeys: Set<String> = [
            "media_resources", "media_list", "tracks",
            "track_list", "audios", "songs", "items",
            "resources", "list", "data",
        ]
        var best: (songs: [Song], path: String) = ([], "none")
        func songsIn(
            _ items: [[String: Any]]
        ) -> [Song] {
            var out: [Song] = []
            var seen = Set<String>()
            for item in items {
                if (item["type"] as? String) == "video" {
                    continue
                }
                guard let track = extractTrack(item),
                      let song = trackToSong(track),
                      !seen.contains(song.id)
                else { continue }
                seen.insert(song.id)
                out.append(song)
            }
            return out
        }
        func walk(
            _ value: Any, path: String, depth: Int
        ) {
            guard depth <= 6 else { return }
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    let childPath = path.isEmpty
                        ? key : "\(path).\(key)"
                    if arrayKeys.contains(key),
                       let items = child
                           as? [[String: Any]] {
                        let songs = songsIn(items)
                        if songs.count > best.songs.count {
                            best = (songs, childPath)
                        }
                    }
                    walk(child, path: childPath,
                         depth: depth + 1)
                }
            } else if let array = value as? [Any] {
                for element in array.prefix(3) {
                    walk(element, path: path + "[]",
                         depth: depth + 1)
                }
            }
        }
        walk(json, path: "", depth: 0)
        if !best.songs.isEmpty { return best }
        // 兜底：深搜 track/track_wrapper 对象。
        var out: [Song] = []
        var seen = Set<String>()
        func hunt(_ value: Any, depth: Int) {
            guard depth <= 7 else { return }
            if let dict = value as? [String: Any] {
                if let track = extractTrack(dict),
                   let song = trackToSong(track),
                   !seen.contains(song.id) {
                    seen.insert(song.id)
                    out.append(song)
                }
                for child in dict.values {
                    hunt(child, depth: depth + 1)
                }
            } else if let array = value as? [Any] {
                for element in array {
                    hunt(element, depth: depth + 1)
                }
            }
        }
        hunt(json, depth: 0)
        return out.isEmpty ? best : (out, "deep-track")
    }

    static func extractTrack(
        _ item: [String: Any]
    ) -> [String: Any]? {
        if let entity = item["entity"] as? [String: Any] {
            // v152：mixed 搜索组内含 playlist/video
            // 条目（qishui-api normalizeMixedResource
            // 按 entity 键分型）——无 track 时直接
            // 弃，不落到条目本身 id+title 误认 track。
            if (entity["video"] != nil
                || entity["ugc_video"] != nil
                || entity["playlist"] != nil),
               entity["track"] == nil,
               entity["track_wrapper"] == nil {
                return nil
            }
            if let wrapper = entity["track_wrapper"]
                as? [String: Any],
               let track = wrapper["track"] as? [String: Any] {
                return track
            }
            if let track = entity["track"] as? [String: Any] {
                return track
            }
            if let media = entity["media"] as? [String: Any],
               let track = extractTrack(media) {
                return track
            }
        }
        if let wrapper = item["track_wrapper"] as? [String: Any],
           let track = wrapper["track"] as? [String: Any] {
            return track
        }
        for key in ["track", "track_info", "song", "audio"] {
            if let track = item[key] as? [String: Any],
               !idString(track, "id").isEmpty {
                return track
            }
        }
        if let media = item["media"] as? [String: Any],
           let track = extractTrack(media) {
            return track
        }
        // 条目本身即 track（id + name/title）。
        if !idString(item, "id").isEmpty,
           (item["name"] as? String) != nil
               || (item["title"] as? String) != nil {
            return item
        }
        return nil
    }

    static func trackToSong(_ track: [String: Any]) -> Song? {
        let id = idString(track, "id")
        guard !id.isEmpty else { return nil }
        var artists: [String] = []
        for artist in track["artists"] as? [[String: Any]] ?? [] {
            var name = firstNonEmpty(
                artist["name"] as? String,
                artist["simple_display_name"] as? String)
            if name.isEmpty,
               let info = artist["user_info"] as? [String: Any] {
                name = info["nickname"] as? String ?? ""
            }
            if !name.isEmpty { artists.append(name) }
        }
        if artists.isEmpty {
            let single = firstNonEmpty(
                track["artist"] as? String,
                track["artist_name"] as? String)
            if !single.isEmpty { artists = [single] }
        }
        var albumName: String?
        var cover = ""
        if let album = track["album"] as? [String: Any] {
            albumName = firstNonEmpty(
                album["name"] as? String,
                album["title"] as? String)
            cover = imageURL(album["url_cover"])
            if cover.isEmpty {
                cover = imageURL(album["cover"])
            }
            if cover.isEmpty {
                cover = album["cover_url"] as? String ?? ""
            }
        } else if let album = track["album"] as? String {
            albumName = album
        }
        if cover.isEmpty { cover = imageURL(track["url_cover"]) }
        if cover.isEmpty { cover = imageURL(track["cover"]) }
        let durationMs = normalizeDurationMs(
            int64Value(track["duration"] ?? track["duration_ms"]))
        // v148：条目若带收藏时间字段取真值（无则 nil，
        // 组装层首次见面打戳兜底）。
        let favoriteTime = Song.extractFavoriteTime(from: [track])
        return Song(
            id: id,
            title: firstNonEmpty(
                track["name"] as? String,
                track["title"] as? String),
            artist: artists.joined(separator: " / "),
            album: albumName,
            source: .qishui,
            duration: TimeInterval(durationMs) / 1000,
            coverURL: Song.normalizedCoverURL(
                cover.isEmpty ? nil : cover),
            favoriteTime: favoriteTime == 0 ? nil : favoriteTime)
    }

    /// 图片对象拼 URL（只认 https urls，缺 uri 拼接、
    /// 缺 ~ 加模板后缀）；纯字符串直接用。
    static func imageURL(_ raw: Any?) -> String {
        if let text = raw as? String { return text }
        guard let image = raw as? [String: Any] else { return "" }
        let uri = image["uri"] as? String ?? ""
        let template = image["template_prefix"] as? String ?? ""
        // v143：抖音系图片对象亦有 url_list 形状。
        let urls = (image["urls"] as? [String])
            ?? (image["url_list"] as? [String]) ?? []
        for var url in urls where url.hasPrefix("https://") {
            if !uri.isEmpty, !url.contains(uri) {
                url = url.hasSuffix("/") ? url + uri
                    : url + "/" + uri
            }
            if !template.isEmpty, !url.contains("~") {
                url += "~" + template + "-resize:240:240.png"
            }
            return url
        }
        return urls.first ?? ""
    }

    static func normalizeDurationMs(_ value: Int64) -> Int64 {
        if value <= 0 { return 0 }
        if value < 10000 { return value * 1000 }
        return value
    }

    // MARK: - 取流 / 解密播放 / 歌词

    private struct StreamInfo {
        var url = ""
        var backupURL = ""
        var spade = ""
        var encrypted = false
        var quality = ""
        var format = ""
        var bitrate: Int64 = 0
        var size: Int64 = 0
        var durationMs: Int64 = 0
    }

    private struct TrackPlayback {
        var trackDurationMs: Int64 = 0
        var streamDurationMs: Int64 = 0
        var lyricContent: String?
        var streams: [StreamInfo] = []
    }

    /// 取流：有 cookie 先 /luna/track，失败/无流兜底
    /// seo_track；无 cookie 直走 seo。v150 真值表
    /// （purpose=play/lyric 只分探针前缀，逻辑同）：
    /// | cookie | luna | seo | 结果 |
    /// | 有 | 有流 | 不走 | luna |
    /// | 有 | 失败/无流/1000016/网络错 | 有流 | seo |
    /// | 有 | 2046 安全验证 | 不走 | 抛 2046 |
    /// | 有 | 失败 | 失败/网络错/无流 | 抛 luna 原错 |
    /// | 无 | 不走(skip-no-cookie) | 有流 | seo |
    /// | 无 | 不走 | 无流 | 回空（上层缓存/报错） |
    /// | 无 | 不走 | 失败/网络错 | 抛 seo 错 |
    /// | 任一 | 取消 | — | 抛取消、不兜底 |
    /// 每程一段探针 <purpose>/<route> http/code/len/
    /// parse/keys/streams/enc/outcome（网络错无 resp
    /// 记 outcome=error-* err=码）。v150 修断点：旧版
    /// seo 的 http 在 do 外，网络错直抛掩盖 luna 原错
    /// 且无探针；luna 取消被吞进 seo 兜底。
    private func fetchPlayback(
        trackID: String, cookie: String?,
        purpose: String = "play"
    ) async throws -> TrackPlayback {
        func probe(
            _ route: String, _ resp: Resp,
            _ playback: TrackPlayback?, _ outcome: String,
            err: String = ""
        ) {
            let streams = playback?.streams ?? []
            let enc = streams.filter { $0.encrypted }.count
            var extra = "streams=\(streams.count) enc=\(enc) "
                + "outcome=\(outcome)"
            if !err.isEmpty { extra += " err=\(err)" }
            probeResp(
                "\(purpose)/\(route)", resp, keys: true,
                extra: extra)
        }
        var lunaError: Error?
        if let cookie, !cookie.isEmpty {
            var lunaResp: Resp?
            do {
                let resp = try await http(
                    method: "GET",
                    url: Self.apiBase + "/luna/track?aid=386088"
                        + "&track_id=" + Self.urlEncode(trackID)
                        + "&media_type=track&device_platform=web",
                    headers: headers(ua: Self.uaPCOld), body: nil,
                    cookie: cookie)
                lunaResp = resp
                let json = try requireOk(resp, "取流")
                let playback = try await parsePlayback(
                    json, cookie: cookie, purpose: purpose)
                if !playback.streams.isEmpty {
                    probe("luna", resp, playback, "ok")
                    return playback
                }
                probe("luna", resp, playback, "empty-fallback-seo")
                lunaError = SodaFailure(
                    code: 0, message: "汽水音乐未返回播放地址")
            } catch is CancellationError {
                noteAuthProbe("\(purpose)/luna outcome=cancel")
                throw CancellationError()
            } catch let failure as SodaFailure
            where failure.code == 2046 {
                if let lunaResp {
                    probe(
                        "luna", lunaResp, nil, "throw-2046",
                        err: "2046")
                } else {
                    noteAuthProbe(
                        "\(purpose)/luna outcome=throw-2046")
                }
                throw failure
            } catch {
                // v149：网络错误与 1000016 也进 seo 兜底
                // （免费歌公开路可播、缓存回退在上层）。
                lunaError = error
                if let lunaResp {
                    probe(
                        "luna", lunaResp, nil,
                        "fail-fallback-seo",
                        err: probeErrorCode(error))
                } else {
                    noteAuthProbe(
                        "\(purpose)/luna outcome="
                        + "error-fallback-seo err="
                        + probeErrorCode(error))
                }
            }
        } else {
            noteAuthProbe("\(purpose)/luna outcome=skip-no-cookie")
        }
        var seoResp: Resp?
        let seoPlayback: TrackPlayback
        do {
            let resp = try await http(
                method: "GET",
                url: Self.betaBase + "/luna/h5/seo_track?track_id="
                    + Self.urlEncode(trackID)
                    + "&device_platform=web",
                headers: headers(ua: Self.uaBrowser), body: nil,
                cookie: cookie)
            seoResp = resp
            let json = try requireOk(resp, "取流")
            seoPlayback = try await parsePlayback(
                json, cookie: cookie, purpose: purpose)
            probe(
                "seo", resp, seoPlayback,
                seoPlayback.streams.isEmpty ? "empty" : "ok")
        } catch is CancellationError {
            noteAuthProbe("\(purpose)/seo outcome=cancel")
            throw CancellationError()
        } catch {
            if let seoResp {
                probe(
                    "seo", seoResp, nil, "fail",
                    err: probeErrorCode(error))
            } else {
                noteAuthProbe(
                    "\(purpose)/seo outcome=error err="
                    + probeErrorCode(error))
            }
            if let lunaError { throw lunaError }
            throw error
        }
        if seoPlayback.streams.isEmpty, let lunaError {
            throw lunaError
        }
        return seoPlayback
    }

    /// 取流响应解析。v150 修断点：旧版只认顶层
    /// track_player，seo_track/data 内层包裹时
    /// track/lyric 找得到、player 找不到→有歌无流
    /// 误判空流。现 wrappers 逐层找 track/lyric/
    /// track_player/audio_info/video_model/
    /// url_player_info，任一层命中即用。
    private func parsePlayback(
        _ json: [String: Any], cookie: String?,
        purpose: String = "play"
    ) async throws -> TrackPlayback {
        var playback = TrackPlayback()
        let data = json["data"] as? [String: Any]
        let wrappers: [[String: Any]] = [
            json,
            json["seo_track"] as? [String: Any],
            data,
            data?["seo_track"] as? [String: Any],
        ].compactMap { $0 }
        func firstDict(_ keys: [String]) -> [String: Any]? {
            for wrapper in wrappers {
                for key in keys {
                    if let dict = wrapper[key] as? [String: Any] {
                        return dict
                    }
                }
            }
            return nil
        }
        let track = firstDict(["track", "track_info"])
        if let track {
            playback.trackDurationMs = Self.normalizeDurationMs(
                Self.int64Value(
                    track["duration"] ?? track["duration_ms"]))
            let audioInfo = (track["audio_info"]
                as? [String: Any]) ?? firstDict(["audio_info"])
            if let audioInfo {
                Self.parsePlayInfoList(
                    audioInfo["play_info_list"]
                        as? [[String: Any]],
                    into: &playback)
            }
        }
        playback.lyricContent =
            firstDict(["lyric"])?["content"] as? String
        let player = firstDict(["track_player"])
        if let player {
            Self.parseVideoModel(
                player["video_model"], into: &playback)
        }
        if playback.streams.isEmpty {
            // video_model 也可能直挂 track/包裹层。
            Self.parseVideoModel(
                track?["video_model"]
                    ?? wrappers.lazy
                        .compactMap { $0["video_model"] }.first,
                into: &playback)
        }
        if playback.streams.isEmpty {
            let infoURL = (player?["url_player_info"] as? String)
                ?? wrappers.lazy
                    .compactMap {
                        $0["url_player_info"] as? String
                    }.first
            if let infoURL, !infoURL.isEmpty {
                await fetchPlayerInfo(
                    infoURL: infoURL, cookie: cookie,
                    purpose: purpose, into: &playback)
            }
        }
        return playback
    }

    private static func parseVideoModel(
        _ raw: Any?, into playback: inout TrackPlayback
    ) {
        var current = raw
        for _ in 0..<3 {
            guard let text = current as? String else { break }
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return }
            guard let parsed = try? JSONSerialization.jsonObject(
                    with: Data(stringifyBigInts(trimmed).utf8))
            else { return }
            current = parsed
        }
        guard let model = current as? [String: Any] else { return }
        let videoDuration = doubleValue(model["video_duration"])
        if videoDuration > 0 {
            playback.streamDurationMs = Int64(videoDuration * 1000)
        }
        if let list = model["video_list"] as? [[String: Any]] {
            for item in list { parseStreamItem(item, into: &playback) }
        } else if let map = model["video_list"]
            as? [String: Any] {
            for key in map.keys.sorted() {
                if let item = map[key] as? [String: Any] {
                    parseStreamItem(item, into: &playback)
                }
            }
        }
    }

    private static func parseStreamItem(
        _ item: [String: Any], into playback: inout TrackPlayback
    ) {
        var stream = StreamInfo()
        stream.url = firstNonEmpty(
            item["main_url"] as? String,
            item["main_play_url"] as? String,
            item["MainPlayUrl"] as? String,
            item["play_url"] as? String)
        stream.backupURL = firstNonEmpty(
            item["backup_url"] as? String,
            item["backup_play_url"] as? String,
            item["BackupPlayUrl"] as? String,
            item["backup_url_1"] as? String)
        if let meta = item["video_meta"] as? [String: Any] {
            stream.quality = meta["quality"] as? String ?? ""
            stream.format = firstNonEmpty(
                meta["vtype"] as? String,
                meta["codec_type"] as? String)
            stream.bitrate = int64Value(meta["bitrate"])
            stream.size = int64Value(meta["size"])
        }
        if stream.quality.isEmpty {
            stream.quality = item["quality"] as? String ?? ""
        }
        if stream.bitrate == 0 {
            stream.bitrate = int64Value(item["bitrate"])
        }
        if stream.size == 0 { stream.size = int64Value(item["size"]) }
        if let enc = item["encrypt_info"] as? [String: Any] {
            stream.encrypted = (enc["encrypt"] as? Bool)
                ?? (intValue(enc["encrypt"]) == 1)
            stream.spade = firstNonEmpty(
                enc["spade_a"] as? String,
                enc["SpadeA"] as? String,
                enc["play_auth"] as? String,
                enc["PlayAuth"] as? String)
        }
        if stream.spade.isEmpty {
            stream.spade = firstNonEmpty(
                item["play_auth"] as? String,
                item["PlayAuth"] as? String,
                item["spade_a"] as? String)
        }
        // v149：encrypt 字段显式 false 时不因带 spade
        // 硬解密明文流；无 encrypt 字段才以 spade 推断。
        let encDict = item["encrypt_info"] as? [String: Any]
        if encDict?["encrypt"] == nil, !stream.spade.isEmpty {
            stream.encrypted = true
        }
        if !stream.url.isEmpty || !stream.backupURL.isEmpty {
            playback.streams.append(stream)
        }
    }

    private static func parsePlayInfoList(
        _ list: [[String: Any]]?, into playback: inout TrackPlayback
    ) {
        for item in list ?? [] {
            var stream = StreamInfo()
            stream.url = firstNonEmpty(
                item["main_play_url"] as? String,
                item["main_url"] as? String)
            stream.backupURL = firstNonEmpty(
                item["backup_play_url"] as? String,
                item["backup_url"] as? String)
            stream.spade = firstNonEmpty(
                item["play_auth"] as? String,
                item["spade_a"] as? String)
            stream.encrypted = !stream.spade.isEmpty
            stream.format = item["format"] as? String ?? ""
            stream.quality = item["quality"] as? String ?? ""
            stream.bitrate = int64Value(item["bitrate"])
            stream.size = int64Value(item["size"])
            let duration = doubleValue(item["duration"])
            if duration > 0 {
                stream.durationMs = Int64(duration * 1000)
            }
            if !stream.url.isEmpty || !stream.backupURL.isEmpty {
                playback.streams.append(stream)
            }
        }
    }

    /// url_player_info 二跳：已签名完整 URL 原样 GET。
    /// v150 修断点：旧版二跳抛错杀整程（luna 明明
    /// 已回包、二跳网络抖动就整首失败进 seo/报错），
    /// 且形状不符静默 return 无探针。现二跳失败只记
    /// <purpose>/player-info 段并回空流，整程去向由
    /// fetchPlayback 真值表定（luna 空→seo，seo 空→
    /// luna 原错/缓存）。Result/Data/PlayInfoList
    /// 大小写变体一并认，keys 探针留形状证据。
    private func fetchPlayerInfo(
        infoURL: String, cookie: String?,
        purpose: String = "play",
        into playback: inout TrackPlayback
    ) async {
        let resp: Resp
        do {
            resp = try await http(
                method: "GET", url: infoURL,
                headers: headers(ua: Self.uaBrowser), body: nil,
                cookie: cookie)
        } catch {
            noteAuthProbe(
                "\(purpose)/player-info outcome=error err="
                + probeErrorCode(error))
            return
        }
        let result = (resp.json?["Result"] as? [String: Any])
            ?? (resp.json?["result"] as? [String: Any])
        let data = (result?["Data"] as? [String: Any])
            ?? (result?["data"] as? [String: Any])
            ?? (resp.json?["Data"] as? [String: Any])
            ?? (resp.json?["data"] as? [String: Any])
        let list = (data?["PlayInfoList"] as? [[String: Any]])
            ?? (data?["play_info_list"] as? [[String: Any]])
            ?? (data?["playInfoList"] as? [[String: Any]])
        guard let list else {
            probeResp(
                "\(purpose)/player-info", resp, keys: true,
                extra: "outcome=no-list")
            return
        }
        var added = 0
        for item in list {
            var stream = StreamInfo()
            stream.url = Self.firstNonEmpty(
                item["MainPlayUrl"] as? String,
                item["main_play_url"] as? String,
                item["main_url"] as? String)
            stream.backupURL = Self.firstNonEmpty(
                item["BackupPlayUrl"] as? String,
                item["backup_play_url"] as? String,
                item["backup_url"] as? String)
            stream.spade = Self.firstNonEmpty(
                item["PlayAuth"] as? String,
                item["play_auth"] as? String,
                item["spade_a"] as? String)
            stream.encrypted = !stream.spade.isEmpty
            stream.format = Self.firstNonEmpty(
                item["Format"] as? String,
                item["format"] as? String)
            stream.quality = Self.firstNonEmpty(
                item["Quality"] as? String,
                item["quality"] as? String)
            stream.bitrate = Self.int64Value(
                item["Bitrate"] ?? item["bitrate"])
            stream.size = Self.int64Value(
                item["Size"] ?? item["size"])
            let duration = Self.doubleValue(
                item["Duration"] ?? item["duration"])
            if duration > 0 {
                stream.durationMs = Int64(duration * 1000)
            }
            if !stream.url.isEmpty || !stream.backupURL.isEmpty {
                playback.streams.append(stream)
                added += 1
            }
        }
        probeResp(
            "\(purpose)/player-info", resp, keys: true,
            extra: "list=\(list.count) streams=\(added) "
                + "outcome=\(added > 0 ? "ok" : "empty")")
    }

    private static func pickStream(
        _ playback: TrackPlayback
    ) -> StreamInfo? {
        playback.streams.max { streamScore($0) < streamScore($1) }
    }

    private static func streamScore(_ stream: StreamInfo) -> Int64 {
        if stream.bitrate > 0 { return stream.bitrate }
        let quality = stream.quality.lowercased()
        if quality.contains("highest") || quality.contains("lossless")
            || quality.contains("flac") { return 900_000 }
        if quality.contains("higher") || quality.contains("high") {
            return 320_000
        }
        if quality.contains("medium") { return 128_000 }
        if quality.contains("low") { return 64_000 }
        return 1
    }

    /// 试听判定真值表：任一时长未知 → 不误杀；
    /// streamMs+2000<trackMs → 试听片段明确报错。
    static func isPreview(
        streamMs: Int64, trackMs: Int64
    ) -> Bool {
        if streamMs <= 0 || trackMs <= 0 { return false }
        return streamMs + 2000 < trackMs
    }

    /// 播放/下载取址：明文回远程 URL；加密整文件下载
    /// 解密进缓存回本地 file（isFromCache，下载侧走
    /// 本地复制分支）。歌词随取流顺带入缓存。
    /// v150 探针链：play start(cookie/cache) →
    /// play/luna|seo（fetchPlayback）→ play candidates
    /// → play/candidate|download|cache → play outcome
    /// 终局，一眼定音断在哪程。真值表：
    /// | 取流 | 候选 | 本地缓存 | 结果 |
    /// | 失败 | — | 有 | 缓存 |
    /// | 失败 | — | 无 | 抛取流错 |
    /// | 有流 | 明文整曲 | 不看 | 远程 URL |
    /// | 有流 | 加密整曲 | 有 | 缓存（免重下） |
    /// | 有流 | 加密整曲 | 无 | 下载解密→缓存文件 |
    /// | 有流 | 逐条失败 | 有 | 缓存 |
    /// | 有流 | 全试听 | 有/无 | 缓存/抛试听 |
    /// | 无流 | — | 有/无 | 缓存/抛无地址 |
    /// | 取消 | 任一 | 不看 | 抛取消（不回缓存防误播） |
    func resolvePlayURL(
        song: Song, session: MusicSession?
    ) async throws -> AudioSource {
        await ensureDevice()
        let cookie = cookie(of: session)
        // v149：本地解密缓存兜底——取流失败/仅试听/
        // 会员到期/登录过期时，本地有整曲就播本地，
        // 不被在线判定挡在门外。v150：hit/miss 都记
        // play/cache 段（miss 只在终局点记，候选内
        // hit 检查不刷屏）。
        func cachedSource(
            _ why: String, probeMiss: Bool = false
        ) -> AudioSource? {
            guard let cached = cachedAudioFile(trackID: song.id)
            else {
                if probeMiss {
                    noteAuthProbe(
                        "play/cache miss why=\(why)")
                }
                return nil
            }
            let format = cached.pathExtension.lowercased()
            let size = ((try? FileManager.default
                .attributesOfItem(atPath: cached.path))?[.size]
                as? NSNumber)?.int64Value ?? -1
            noteAuthProbe(
                "play/cache hit why=\(why) format=\(format) "
                + "size=\(size)")
            return AudioSource(
                url: cached, md5: nil, format: format,
                quality: .exhigh, isDolby: false,
                isFromCache: true, cacheKey: "sq|\(song.id)")
        }
        noteAuthProbe(
            "play start cookie=\(cookie?.isEmpty == false ? 1 : 0) "
            + "cache=\(cachedAudioFile(trackID: song.id) != nil ? "hit" : "miss")")
        let playback: TrackPlayback
        do {
            playback = try await fetchPlayback(
                trackID: song.id, cookie: cookie)
        } catch is CancellationError {
            noteAuthProbe("play outcome=cancel")
            throw CancellationError()
        } catch {
            if let cached = cachedSource(
                "fetch-fail", probeMiss: true) {
                noteAuthProbe("play outcome=cache-fetch-fail")
                return cached
            }
            noteAuthProbe(
                "play outcome=throw-fetch err="
                + probeErrorCode(error))
            throw error
        }
        if let content = playback.lyricContent,
           let lrc = Self.lyricToLRC(content) {
            lock.lock()
            lyricCache[song.id] = lrc
            lyricMissAt.removeValue(forKey: song.id)
            lock.unlock()
        } else {
            // v149：取流无词即记 miss，免 loadLyrics
            // 紧接着重复取流一轮。
            lock.lock()
            if lyricCache[song.id] == nil {
                lyricMissAt[song.id] = Date()
            }
            lock.unlock()
        }
        let trackMs = playback.trackDurationMs > 0
            ? playback.trackDurationMs
            : Int64(song.duration * 1000)
        // v149：候选流逐条试（码率降序），试听流先滤掉；
        // 任一环节失败换下一条，不再只试最高码率一条。
        let candidates = playback.streams.sorted {
            Self.streamScore($0) > Self.streamScore($1)
        }
        func isPreviewStream(_ stream: StreamInfo) -> Bool {
            let streamMs = stream.durationMs > 0
                ? stream.durationMs
                : playback.streamDurationMs
            return Self.isPreview(
                streamMs: streamMs, trackMs: trackMs)
        }
        let previewCount = candidates
            .filter { isPreviewStream($0) }.count
        let encCount = candidates
            .filter { $0.encrypted }.count
        noteAuthProbe(
            "play candidates=\(candidates.count) "
            + "enc=\(encCount) preview=\(previewCount) "
            + "trackMs=\(trackMs)")
        var lastError: Error?
        var sawPreview = false
        for stream in candidates {
            if isPreviewStream(stream) {
                sawPreview = true
                continue
            }
            var stage = stream.encrypted ? "spade" : "plain-url"
            do {
                if !stream.encrypted {
                    let urlText = stream.url.isEmpty
                        ? stream.backupURL : stream.url
                    guard let url = URL(string: urlText) else {
                        throw SodaFailure(
                            code: 0,
                            message: "汽水音乐播放地址无效")
                    }
                    let format = Self.normalizeFormat(
                        stream.format, url: urlText)
                    noteAuthProbe(
                        "play outcome=plain format=\(format)")
                    return AudioSource(
                        url: url, md5: nil, format: format,
                        quality: .exhigh, isDolby: false,
                        isFromCache: false, cacheKey: nil)
                }
                if let cached = cachedSource("hit") {
                    noteAuthProbe("play outcome=cache-hit")
                    return cached
                }
                let key = try Self.spadeToKey(stream.spade)
                stage = "download"
                let encrypted = try await downloadBytes(stream)
                stage = "decrypt"
                let decrypted = try Self.decryptCENC(
                    encrypted, key: key)
                stage = "write-cache"
                let file = try writeCacheAudio(
                    trackID: song.id, decrypted: decrypted)
                noteAuthProbe(
                    "play outcome=decrypted "
                    + "format=\(decrypted.format) "
                    + "size=\(decrypted.bytes.count)")
                return AudioSource(
                    url: file, md5: nil,
                    format: decrypted.format,
                    quality: .exhigh, isDolby: false,
                    isFromCache: true,
                    cacheKey: "sq|\(song.id)")
            } catch is CancellationError {
                noteAuthProbe(
                    "play outcome=cancel stage=\(stage)")
                throw CancellationError()
            } catch {
                lastError = error
                noteAuthProbe(
                    "play/candidate fail stage=\(stage) "
                    + "enc=\(stream.encrypted ? 1 : 0) "
                    + "format=\(stream.format.isEmpty ? "-" : stream.format) "
                    + "err=\(probeErrorCode(error)) next")
                continue
            }
        }
        let why = sawPreview && lastError == nil
            ? "preview"
            : (candidates.isEmpty ? "no-stream" : "candidate-fail")
        if let cached = cachedSource(why, probeMiss: true) {
            noteAuthProbe("play outcome=cache-\(why)")
            return cached
        }
        if sawPreview, lastError == nil {
            noteAuthProbe("play outcome=throw-preview-only")
            throw SodaFailure(
                code: 0,
                message: "汽水音乐仅返回试听片段"
                    + "（可能需要会员），无法播放整曲")
        }
        if let lastError {
            noteAuthProbe(
                "play outcome=throw-candidate err="
                + probeErrorCode(lastError))
            throw lastError
        }
        noteAuthProbe("play outcome=throw-no-stream")
        throw SodaFailure(
            code: 0,
            message: "汽水音乐未返回播放地址"
                + "（可能需要会员或已下架）")
    }

    private static func normalizeFormat(
        _ format: String, url: String
    ) -> String {
        let text = format.lowercased()
        if text.contains("flac") { return "flac" }
        if text.contains("mp3") { return "mp3" }
        if text.contains("aac") || text.contains("m4a")
            || text.contains("mp4") { return "m4a" }
        let lower = url.lowercased()
        if lower.contains(".flac") { return "flac" }
        if lower.contains(".mp3") { return "mp3" }
        return "m4a"
    }

    private func cacheDirectory() -> URL? {
        guard let caches = FileManager.default.urls(
                for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let directory = caches.appendingPathComponent(
            "soda-audio", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func cachedAudioFile(trackID: String) -> URL? {
        guard let directory = cacheDirectory() else { return nil }
        for ext in ["m4a", "flac"] {
            let file = directory.appendingPathComponent(
                "\(trackID).\(ext)")
            // v149：坏缓存不永久化——过小文件视为截断/
            // 坏解密，删掉走重新取流解密。
            if let size = try? FileManager.default.attributesOfItem(
                    atPath: file.path)[.size] as? Int64,
               size > 32 * 1024 {
                return file
            }
            try? FileManager.default.removeItem(at: file)
        }
        return nil
    }

    private func writeCacheAudio(
        trackID: String,
        decrypted: (bytes: Data, format: String)
    ) throws -> URL {
        guard let directory = cacheDirectory() else {
            throw SodaFailure(
                code: 0, message: "汽水音乐缓存目录不可用")
        }
        let file = directory.appendingPathComponent(
            "\(trackID).\(decrypted.format)")
        // v149：临时文件带 UUID 防同曲并发交错写；
        // 写新格式删旧格式，免旧 m4a 永远优先命中。
        let temporary = directory.appendingPathComponent(
            "\(trackID)-\(UUID().uuidString).part")
        try decrypted.bytes.write(to: temporary)
        for ext in ["m4a", "flac"] {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(
                    "\(trackID).\(ext)"))
        }
        try FileManager.default.moveItem(at: temporary, to: file)
        pruneCache(directory: directory, keep: file)
        return file
    }

    /// 解密缓存上限 200MB，超限删最旧（当前文件保留）。
    private func pruneCache(directory: URL, keep: URL) {
        let keys: [URLResourceKey] = [
            .fileSizeKey, .contentModificationDateKey,
        ]
        guard let files = try? FileManager.default
                .contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: keys)
        else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((
                file, size,
                values?.contentModificationDate ?? .distantPast))
        }
        guard total > 200 * 1024 * 1024 else { return }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if total <= 200 * 1024 * 1024 { break }
            if entry.url == keep { continue }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// 加密流整文件下载：main→backup 逐个试，每程
    /// play/download route/http/size 或 err 定音；
    /// 取消立即抛、不试 backup（v150，旧版吞取消）。
    private func downloadBytes(_ stream: StreamInfo) async throws
        -> Data {
        var lastError: Error?
        let routes = [("main", stream.url),
                      ("backup", stream.backupURL)]
        for (route, urlText) in routes where !urlText.isEmpty {
            guard let url = URL(string: urlText) else {
                noteAuthProbe(
                    "play/download route=\(route) "
                    + "outcome=bad-url")
                continue
            }
            var request = URLRequest(url: url)
            request.setValue(
                Self.uaBrowser, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 60
            do {
                let (data, response) = try await urlSession
                    .data(for: request)
                let status = (response as? HTTPURLResponse)?
                    .statusCode ?? 0
                guard status == 200 else {
                    throw SodaFailure(
                        code: status,
                        message: "汽水音乐音频下载失败"
                            + "（HTTP \(status)）")
                }
                guard data.count <= 256 * 1024 * 1024 else {
                    throw SodaFailure(
                        code: 0, message: "汽水音乐音频文件过大")
                }
                noteAuthProbe(
                    "play/download route=\(route) "
                    + "http=\(status) size=\(data.count) "
                    + "outcome=ok")
                return data
            } catch is CancellationError {
                noteAuthProbe(
                    "play/download route=\(route) "
                    + "outcome=cancel")
                throw CancellationError()
            } catch {
                lastError = error
                noteAuthProbe(
                    "play/download route=\(route) "
                    + "outcome=fail err="
                    + probeErrorCode(error))
            }
        }
        throw lastError ?? SodaFailure(
            code: 0, message: "汽水音乐音频下载失败")
    }

    /// 歌词：随取流响应（无独立接口），逐字转 LRC；
    /// 内存缓存 + 未命中 10 分钟。
    func lyrics(
        song: Song, session: MusicSession?
    ) async throws -> String {
        lock.lock()
        let cached = lyricCache[song.id]
        let missAt = lyricMissAt[song.id]
        lock.unlock()
        if let cached { return cached }
        if let missAt, Date().timeIntervalSince(missAt) < 600 {
            throw SodaFailure(
                code: 0, message: "汽水音乐这首歌没有歌词")
        }
        await ensureDevice()
        let playback = try await fetchPlayback(
            trackID: song.id, cookie: cookie(of: session),
            purpose: "lyric")
        guard let content = playback.lyricContent,
              let lrc = Self.lyricToLRC(content)
        else {
            lock.lock()
            lyricMissAt[song.id] = Date()
            lock.unlock()
            noteAuthProbe("lyric none")
            throw SodaFailure(
                code: 0, message: "汽水音乐这首歌没有歌词")
        }
        lock.lock()
        lyricCache[song.id] = lrc
        lock.unlock()
        noteAuthProbe("lyric ok len=\(lrc.count)")
        return lrc
    }

    /// 逐字格式 [行起始ms,行时长ms]<词标记>文本 转 LRC。
    static func lyricToLRC(_ content: String?) -> String? {
        guard let content else { return nil }
        let text = content.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        let linePattern = try? NSRegularExpression(
            pattern: #"^\[(\d+),(\d+)\](.*)$"#)
        let tagPattern = try? NSRegularExpression(
            pattern: "<[^>]*>")
        func stripTags(_ value: String) -> String {
            guard let tagPattern else { return value }
            return tagPattern.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..., in: value),
                withTemplate: "")
        }
        var out = ""
        var any = false
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if let linePattern,
               let match = linePattern.firstMatch(
                   in: line,
                   range: NSRange(line.startIndex..., in: line)),
               let startRange = Range(match.range(at: 1), in: line),
               let bodyRange = Range(match.range(at: 3), in: line),
               let startMs = Int64(line[startRange]) {
                let body = stripTags(String(line[bodyRange]))
                    .trimmingCharacters(in: .whitespaces)
                let totalSeconds = startMs / 1000
                out += String(
                    format: "[%02d:%02d.%02d]%@\n",
                    totalSeconds / 60, totalSeconds % 60,
                    (startMs % 1000) / 10, body)
                any = true
            } else {
                out += stripTags(line)
                    .trimmingCharacters(in: .whitespaces) + "\n"
                any = true
            }
        }
        return any ? out : nil
    }

    // MARK: - PlayAuth 解密（spade → key → CENC AES-CTR）

    /// 第一层：spade(base64) → 16 字节 AES-128 key。
    /// padding=(b0^b1^b2)-48；p=b[1..<len-padding]；
    /// plain[i]=((p[i]^buff[i])-popcount(i)-21) mod 255
    /// （buff=[0xFA,0x55]+p）；skip=base36(plain[0])；
    /// 密钥串=plain[1..<len-skip] 须为 32 位 hex。
    static func spadeToKey(_ spade: String) throws -> [UInt8] {
        let trimmed = spade.trimmingCharacters(in: .whitespaces)
        var decoded = Data(base64Encoded: trimmed)
        if decoded == nil {
            var normalized = trimmed
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while normalized.count % 4 != 0 { normalized += "=" }
            decoded = Data(base64Encoded: normalized)
        }
        guard let bytes = decoded, bytes.count >= 4 else {
            throw SodaFailure(
                code: 0, message: "汽水音乐播放密钥无效")
        }
        let b = [UInt8](bytes)
        let padding = Int(b[0] ^ b[1] ^ b[2]) - 48
        let payloadCount = b.count - 1 - padding
        guard padding >= 0, payloadCount > 0 else {
            throw SodaFailure(
                code: 0, message: "汽水音乐播放密钥无效")
        }
        let payload = Array(b[1..<(1 + payloadCount)])
        var plain: [UInt8] = []
        plain.reserveCapacity(payloadCount)
        for index in 0..<payloadCount {
            let buff: UInt8 = index == 0 ? 0xFA
                : index == 1 ? 0x55 : payload[index - 2]
            var value = Int(payload[index] ^ buff)
                - index.nonzeroBitCount - 21
            while value < 0 { value += 255 }
            plain.append(UInt8(value & 0xff))
        }
        guard plain.count >= 2 else {
            throw SodaFailure(
                code: 0, message: "汽水音乐播放密钥无效")
        }
        func base36(_ byte: UInt8) -> Int {
            switch byte {
            case 48...57: return Int(byte - 48)
            case 97...122: return Int(byte - 97) + 10
            case 65...90: return Int(byte - 65) + 10
            default: return -1
            }
        }
        let skip = base36(plain[0])
        let end = plain.count - skip
        guard skip >= 0, end > 1 else {
            throw SodaFailure(
                code: 0, message: "汽水音乐播放密钥无效")
        }
        let hex = String(
            bytes: plain[1..<end], encoding: .ascii)?
            .lowercased() ?? ""
        guard hex.count == 32,
              hex.allSatisfy({ $0.isHexDigit })
        else {
            throw SodaFailure(
                code: 0, message: "汽水音乐播放密钥无效")
        }
        var key: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            key.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return key
    }

    private struct MP4Box {
        var type: String
        var start: Int
        var content: Int
        var end: Int
    }

    private static func u32(_ data: [UInt8], _ offset: Int) -> Int64 {
        (Int64(data[offset]) << 24) | (Int64(data[offset + 1]) << 16)
            | (Int64(data[offset + 2]) << 8)
            | Int64(data[offset + 3])
    }

    private static func u64(_ data: [UInt8], _ offset: Int) -> Int64 {
        (u32(data, offset) << 32) | u32(data, offset + 4)
    }

    private static func u16(_ data: [UInt8], _ offset: Int) -> Int {
        (Int(data[offset]) << 8) | Int(data[offset + 1])
    }

    private static func boxType(
        _ data: [UInt8], _ offset: Int
    ) -> String {
        String(bytes: data[offset..<(offset + 4)], encoding: .ascii)
            ?? ""
    }

    private static func parseBoxes(
        _ data: [UInt8], from: Int, to: Int
    ) -> [MP4Box] {
        var out: [MP4Box] = []
        var position = from
        while position + 8 <= to, position + 8 <= data.count {
            var size = u32(data, position)
            let type = boxType(data, position + 4)
            var header = 8
            if size == 1 {
                if position + 16 > data.count { break }
                size = u64(data, position + 8)
                header = 16
            } else if size == 0 {
                size = Int64(data.count - position)
            }
            if size < Int64(header)
                || Int64(position) + size > Int64(data.count) {
                break
            }
            let end = min(position + Int(size), data.count)
            out.append(MP4Box(
                type: type, start: position,
                content: position + header, end: end))
            if end <= position { break }
            position = end
        }
        return out
    }

    private static func findBox(
        _ data: [UInt8], from: Int, to: Int, type: String
    ) -> MP4Box? {
        parseBoxes(data, from: from, to: to)
            .first { $0.type == type }
    }

    /// 第二层：CENC MP4 逐 sample AES-128-CTR 解密
    /// （subsample 明文段不消耗 keystream）；enca 改回
    /// frma 原格式出 m4a，含 dfLa 抽裸 FLAC。
    static func decryptCENC(
        _ input: Data, key: [UInt8]
    ) throws -> (bytes: Data, format: String) {
        func failure(_ message: String) -> SodaFailure {
            SodaFailure(code: 0, message: "汽水音乐音频解密失败：\(message)")
        }
        guard input.count >= 16 else { throw failure("文件太小") }
        var data = [UInt8](input)
        guard let moov = findBox(
                data, from: 0, to: data.count, type: "moov"),
              let mdat = findBox(
                data, from: 0, to: data.count, type: "mdat"),
              let trak = findBox(
                data, from: moov.content, to: moov.end,
                type: "trak"),
              let mdia = findBox(
                data, from: trak.content, to: trak.end,
                type: "mdia"),
              let minf = findBox(
                data, from: mdia.content, to: mdia.end,
                type: "minf"),
              let stbl = findBox(
                data, from: minf.content, to: minf.end,
                type: "stbl")
        else { throw failure("容器结构不完整") }
        let stsd = findBox(
            data, from: stbl.content, to: stbl.end, type: "stsd")
        guard let stsz = findBox(
                data, from: stbl.content, to: stbl.end,
                type: "stsz")
        else { throw failure("缺 sample 表") }
        let stsc = findBox(
            data, from: stbl.content, to: stbl.end, type: "stsc")
        let stco = findBox(
                data, from: stbl.content, to: stbl.end, type: "stco")
            ?? findBox(
                data, from: stbl.content, to: stbl.end, type: "co64")
        guard let senc = findBox(
                data, from: stbl.content, to: stbl.end, type: "senc")
            ?? findBox(
                data, from: moov.content, to: moov.end, type: "senc")
        else { throw failure("缺加密表") }

        var frmaFormat: String?
        var dfLaPayload: [UInt8]?
        var encaTypeOffset = -1
        var ivSize = 8
        if let stsd, stsd.content + 8 <= stsd.end {
            let entries = parseBoxes(
                data, from: stsd.content + 8, to: stsd.end)
            if let entry = entries.first {
                if entry.type == "enca" {
                    encaTypeOffset = entry.start + 4
                }
                frmaFormat = scanChildFormat(data, entry, "frma")
                dfLaPayload = scanChildPayload(data, entry, "dfLa")
                let tencIV = scanTencIVSize(data, entry)
                if tencIV == 8 || tencIV == 16 { ivSize = tencIV }
            }
        }

        guard stsz.content + 12 <= stsz.end else {
            throw failure("sample 表损坏")
        }
        let uniformSize = Int(u32(data, stsz.content + 4))
        let sampleCount = Int(u32(data, stsz.content + 8))
        guard sampleCount > 0, sampleCount <= 2_000_000 else {
            throw failure("sample 数无效")
        }
        // v149：表边界校验，截断表抛错不越界崩溃。
        if uniformSize == 0 {
            guard stsz.content + 12 + sampleCount * 4
                    <= stsz.end else {
                throw failure("sample 表截断")
            }
        }
        var sizes: [Int] = []
        sizes.reserveCapacity(sampleCount)
        for index in 0..<sampleCount {
            sizes.append(uniformSize != 0
                ? uniformSize
                : Int(u32(data, stsz.content + 12 + index * 4)))
        }
        let offsets = sampleOffsets(
            data, stsc: stsc, stco: stco, sizes: sizes, mdat: mdat)

        guard senc.content + 8 <= senc.end else {
            throw failure("加密表损坏")
        }
        let sencFlags = Int(u32(data, senc.content) & 0xff_ffff)
        let hasSubsamples = sencFlags & 0x02 != 0
        let sencCount = Int(u32(data, senc.content + 4))
        // v149：senc 少于 sample 时剩余保持加密也曾
        // 报成功入缓存——整表不齐直接抛错换候选流。
        guard sencCount >= sampleCount else {
            throw failure("加密表不完整")
        }
        guard offsets.count >= sampleCount else {
            throw failure("sample 偏移表不完整")
        }
        let count = sampleCount
        var samples = parseSenc(
            data, senc: senc, count: count, ivSize: ivSize,
            hasSubsamples: hasSubsamples)
        if samples == nil {
            let other = ivSize == 8 ? 16 : 8
            samples = parseSenc(
                data, senc: senc, count: count, ivSize: other,
                hasSubsamples: hasSubsamples)
        }
        guard let samples else { throw failure("加密表解析失败") }

        for index in 0..<count {
            let sample = samples[index]
            let offset = offsets[index]
            let size = sizes[index]
            guard offset >= 0, offset + size <= data.count else {
                throw failure("sample 越界")
            }
            var iv16 = [UInt8](repeating: 0, count: 16)
            for position in 0..<min(sample.iv.count, 16) {
                iv16[position] = sample.iv[position]
            }
            var cryptor: CCCryptorRef?
            let status = CCCryptorCreateWithMode(
                CCOperation(kCCDecrypt), CCMode(kCCModeCTR),
                CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                iv16, key, key.count, nil, 0, 0,
                CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            guard status == CCCryptorStatus(kCCSuccess),
                  let cryptor else {
                throw failure("解密器创建失败")
            }
            defer { CCCryptorRelease(cryptor) }
            func decryptRange(_ start: Int, _ length: Int) throws {
                guard length > 0 else { return }
                var output = [UInt8](repeating: 0, count: length)
                var moved = 0
                let updateStatus = data.withUnsafeBufferPointer {
                    inputBuffer in
                    output.withUnsafeMutableBufferPointer {
                        outputBuffer in
                        CCCryptorUpdate(
                            cryptor,
                            inputBuffer.baseAddress! + start,
                            length,
                            outputBuffer.baseAddress, length,
                            &moved)
                    }
                }
                guard updateStatus == CCCryptorStatus(kCCSuccess),
                      moved == length else {
                    throw failure("sample 解密失败")
                }
                data.replaceSubrange(
                    start..<(start + length), with: output)
            }
            if let subsamples = sample.subsamples {
                var position = 0
                for sub in subsamples {
                    position += sub.clear
                    guard position <= size else {
                        throw failure("subsample 越界")
                    }
                    if sub.encrypted > 0 {
                        guard position + sub.encrypted <= size
                        else { throw failure("subsample 越界") }
                        try decryptRange(
                            offset + position, sub.encrypted)
                        position += sub.encrypted
                    }
                }
            } else {
                try decryptRange(offset, size)
            }
        }

        if let dfLaPayload, dfLaPayload.count > 4 {
            var flac = Data("fLaC".utf8)
            flac.append(contentsOf: dfLaPayload.dropFirst(4))
            for index in 0..<count {
                flac.append(contentsOf:
                    data[offsets[index]..<(offsets[index]
                        + sizes[index])])
            }
            return (flac, "flac")
        }
        if encaTypeOffset >= 0 {
            var format = frmaFormat ?? "mp4a"
            if format.count != 4
                || !format.allSatisfy({ $0.isASCII }) {
                format = "mp4a"
            }
            let formatBytes = [UInt8](format.utf8)
            for index in 0..<4 {
                data[encaTypeOffset + index] = formatBytes[index]
            }
            return (Data(data), format == "fLaC" ? "flac" : "m4a")
        }
        return (Data(data), "m4a")
    }

    private static func scanChildBox(
        _ data: [UInt8], _ entry: MP4Box, _ type: String
    ) -> Int {
        var position = entry.content
        while position + 8 <= entry.end {
            if boxType(data, position + 4) == type {
                let size = u32(data, position)
                if size >= 8,
                   Int64(position) + size <= Int64(entry.end) {
                    return position
                }
            }
            position += 1
        }
        return -1
    }

    private static func scanChildFormat(
        _ data: [UInt8], _ entry: MP4Box, _ type: String
    ) -> String? {
        let position = scanChildBox(data, entry, type)
        guard position >= 0, u32(data, position) >= 12
        else { return nil }
        return boxType(data, position + 8)
    }

    private static func scanChildPayload(
        _ data: [UInt8], _ entry: MP4Box, _ type: String
    ) -> [UInt8]? {
        let position = scanChildBox(data, entry, type)
        guard position >= 0 else { return nil }
        let size = Int(u32(data, position))
        return Array(data[(position + 8)..<(position + size)])
    }

    private static func scanTencIVSize(
        _ data: [UInt8], _ entry: MP4Box
    ) -> Int {
        let position = scanChildBox(data, entry, "tenc")
        guard position >= 0 else { return -1 }
        let size = Int(u32(data, position))
        let payload = position + 8
        guard size >= 15 else { return -1 }
        let version = Int(data[payload])
        let ivOffset = payload + 6 + (version >= 1 ? 1 : 0)
        guard ivOffset < position + size else { return -1 }
        return Int(data[ivOffset])
    }

    private static func sampleOffsets(
        _ data: [UInt8], stsc: MP4Box?, stco: MP4Box?,
        sizes: [Int], mdat: MP4Box
    ) -> [Int] {
        func sequential() -> [Int] {
            var offsets: [Int] = []
            var position = mdat.content
            for size in sizes {
                offsets.append(position)
                position += size
            }
            return offsets
        }
        guard let stsc, let stco else { return sequential() }
        let is64 = stco.type == "co64"
        let chunkCount = Int(u32(data, stco.content + 4))
        guard chunkCount > 0, chunkCount <= 1_000_000 else {
            return sequential()
        }
        var chunkOffsets: [Int] = []
        for index in 0..<chunkCount {
            let value = is64
                ? u64(data, stco.content + 8 + index * 8)
                : u32(data, stco.content + 8 + index * 4)
            chunkOffsets.append(Int(value))
        }
        let entryCount = Int(u32(data, stsc.content + 4))
        var offsets = [Int](repeating: 0, count: sizes.count)
        var sampleIndex = 0
        for chunk in 1...chunkCount where sampleIndex < sizes.count {
            var perChunk = -1
            for entry in 0..<entryCount {
                let firstChunk = Int(
                    u32(data, stsc.content + 8 + entry * 12))
                if firstChunk <= chunk {
                    perChunk = Int(u32(
                        data, stsc.content + 8 + entry * 12 + 4))
                }
            }
            guard perChunk > 0 else { return sequential() }
            var position = chunkOffsets[chunk - 1]
            for _ in 0..<perChunk where sampleIndex < sizes.count {
                offsets[sampleIndex] = position
                position += sizes[sampleIndex]
                sampleIndex += 1
            }
        }
        guard sampleIndex >= sizes.count else { return sequential() }
        for index in sizes.indices {
            if offsets[index] < 0
                || offsets[index] + sizes[index] > data.count {
                return sequential()
            }
        }
        return offsets
    }

    private struct SencSample {
        var iv: [UInt8]
        var subsamples: [(clear: Int, encrypted: Int)]?
    }

    private static func parseSenc(
        _ data: [UInt8], senc: MP4Box, count: Int,
        ivSize: Int, hasSubsamples: Bool
    ) -> [SencSample]? {
        var out: [SencSample] = []
        var position = senc.content + 8
        for _ in 0..<count {
            guard position + ivSize <= senc.end else { return nil }
            var sample = SencSample(
                iv: Array(data[position..<(position + ivSize)]),
                subsamples: nil)
            position += ivSize
            if hasSubsamples {
                guard position + 2 <= senc.end else { return nil }
                let subCount = u16(data, position)
                position += 2
                var subs: [(clear: Int, encrypted: Int)] = []
                for _ in 0..<subCount {
                    guard position + 6 <= senc.end else {
                        return nil
                    }
                    subs.append((
                        clear: u16(data, position),
                        encrypted: Int(u32(data, position + 2))))
                    position += 6
                }
                sample.subsamples = subs
            }
            out.append(sample)
        }
        return out
    }
}

/// v154 sign-web 单形结果：响应文本回 SodaClient
/// 同口径解析；initNote 只在 fresh 初始化时有值；
/// signNote 只记签名参数名；rotatedCookies 为页面
/// 内轮换的会话 cookie（name=value，合并回存量
/// 会话用，不进探针）。
private struct SodaWebSearchResult {
    var status: Int
    var text: String
    var contentType: String
    var signNote: String
    var initNote: String?
    var injectedCookies: Int
    var rotatedCookies: [String]
}

/// fetch 结果一次性续体盒：JS 完成 / Swift 超时 /
/// 任务取消三路竞速，只许一路 resume（NSLock
/// 守卫，三路线程不定）。
private final class SodaWebSearchOnceBox {
    private let lock = NSLock()
    private var continuation:
        CheckedContinuation<SodaWebSearchResult, Error>?
    private var done = false

    func install(
        _ continuation:
            CheckedContinuation<SodaWebSearchResult, Error>
    ) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    @discardableResult
    func succeed(_ result: SodaWebSearchResult) -> Bool {
        lock.lock()
        guard !done, let continuation else {
            lock.unlock()
            return false
        }
        done = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: result)
        return true
    }

    @discardableResult
    func fail(_ error: Error) -> Bool {
        lock.lock()
        guard !done, let continuation else {
            lock.unlock()
            return false
        }
        done = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(throwing: error)
        return true
    }
}

/// v154 本机签名执行器：隐藏 WKWebView 常驻复用，
/// 官方 sdk-glue/bdms 在页面上下文给搜索 fetch
/// 签名（初始化链与 SodaLoginView 登录页同口径，
/// 唯一差异 bdms paths 加 '/luna'）。串行执行
/// （mutex），翻页/复搜 warm 复用不重跑初始化；
/// 初始化失败缓存 60 秒防逐形连撞；fetch 超时/
/// JS 异常/内容进程终止拆页，下次重建。
/// 探针只记事件/码/参数名，绝不记 cookie/token/
/// 签名值（cookie 值只经 WKHTTPCookieStore 与
/// rotatedCookies 回合并路径，不进日志）。
@MainActor
private final class SodaWebSearchRunner: NSObject,
    WKNavigationDelegate {
    static let shared = SodaWebSearchRunner()

    private var webView: WKWebView?
    private var ready = false
    private var initFailure: (code: Int, at: Date)?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private override init() { super.init() }

    func fetch(
        url: String, headers: [String: String],
        cookie: String?, sessionCookieNames: Set<String>
    ) async throws -> SodaWebSearchResult {
        await acquire()
        do {
            let result = try await fetchLocked(
                url: url, headers: headers, cookie: cookie,
                sessionCookieNames: sessionCookieNames)
            release()
            return result
        } catch {
            release()
            throw error
        }
    }

    // MARK: - 串行门
    // 真值表：busy=否 → 占门直行；busy=是 → 入队
    // 等待，release 时所有权直传队首（busy 不落
    // 否）；等待中被取消 → 轮到时 fetchLocked 首检
    // 取消抛 CancellationError 并释放，不发请求。

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func fetchLocked(
        url: String, headers: [String: String],
        cookie: String?, sessionCookieNames: Set<String>
    ) async throws -> SodaWebSearchResult {
        if Task.isCancelled { throw CancellationError() }
        if let failure = initFailure,
           Date().timeIntervalSince(failure.at) < 60 {
            throw SodaClient.SodaFailure(
                code: failure.code,
                message: "汽水音乐本机签名初始化失败")
        }
        let webView = try ensureWebView()
        let injected = await syncCookies(
            cookie: cookie,
            sessionCookieNames: sessionCookieNames)
        var initNote: String?
        if !ready {
            do {
                initNote = try await loadAndWaitReady(webView)
            } catch let error as SodaClient.SodaFailure {
                initFailure = (error.code, Date())
                teardown()
                throw error
            }
            // 取消不拆页：页面继续初始化，下次 fetch
            // 接着轮询同一页状态。
        }
        var result: SodaWebSearchResult
        do {
            result = try await jsFetch(
                webView, url: url, headers: headers)
        } catch let error as SodaClient.SodaFailure
            where error.code == -7103 || error.code == -7104 {
            teardown()
            throw error
        }
        result.initNote = initNote
        result.injectedCookies = injected
        if cookie != nil {
            result.rotatedCookies = await harvestCookies(
                sessionCookieNames: sessionCookieNames)
        }
        return result
    }

    // MARK: - 隐藏页挂载（同登录页：全尺寸垫底、
    // alpha 0.01、不吃触摸，窗口尺寸与真机一致）

    private func keyWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    private func ensureWebView() throws -> WKWebView {
        guard let window = keyWindow() else {
            throw SodaClient.SodaFailure(
                code: -7105,
                message: "汽水音乐本机签名无可用窗口")
        }
        if let webView {
            if webView.window == nil {
                webView.removeFromSuperview()
                webView.frame = window.bounds
                window.addSubview(webView)
            } else {
                webView.frame = window.bounds
            }
            return webView
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(
            frame: window.bounds, configuration: configuration)
        webView.navigationDelegate = self
        webView.isUserInteractionEnabled = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.alpha = 0.01
        webView.accessibilityElementsHidden = true
        webView.autoresizingMask = [
            .flexibleWidth, .flexibleHeight,
        ]
        window.addSubview(webView)
        self.webView = webView
        ready = false
        return webView
    }

    private func teardown() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView?.navigationDelegate = nil
        webView = nil
        ready = false
    }

    // MARK: - WKNavigationDelegate
    // 只许 api.qishui.com 主框架导航（自备页 baseURL
    // 同域）；外跳一律取消，防 bdms/脚本把签名页
    // 带走。页面被同域导航替换（path 非 "/"）或
    // 内容进程终止 → ready 失效，下次 fetch 重建。

    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(
            navigationAction.request.url?.host
                == "api.qishui.com" ? .allow : .cancel)
    }

    nonisolated func webView(
        _ webView: WKWebView, didFinish navigation: WKNavigation!
    ) {
        let path = webView.url?.path ?? ""
        Task { @MainActor [weak self] in
            guard let self, self.ready,
                  !path.isEmpty, path != "/" else { return }
            self.ready = false
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(
        _ webView: WKWebView
    ) {
        Task { @MainActor [weak self] in
            self?.teardown()
        }
    }

    // MARK: - Cookie 同步
    // 真值表：有会话 → 存量 cookie 全量注入
    // .qishui.com（覆盖 store 旧值，fetch 带当前
    // 登录态）；无会话 → 删 store 内会话名 cookie
    // （防旧登录残留冒充游客，ttwid 等设备 cookie
    // 保留）。注入数回探针 ckinj 定音注入成败。

    private func allCookies(
        _ store: WKHTTPCookieStore
    ) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
    }

    private func syncCookies(
        cookie: String?, sessionCookieNames: Set<String>
    ) async -> Int {
        let store = WKWebsiteDataStore.default().httpCookieStore
        guard let cookie else {
            for stale in await allCookies(store)
            where stale.domain.hasSuffix("qishui.com")
                && sessionCookieNames.contains(stale.name) {
                await withCheckedContinuation {
                    (continuation:
                        CheckedContinuation<Void, Never>) in
                    store.delete(stale) {
                        continuation.resume()
                    }
                }
            }
            return 0
        }
        var injected = 0
        let jar = SodaClient.parseCookieString(cookie)
        for (name, value) in jar where !value.isEmpty {
            guard let httpCookie = HTTPCookie(properties: [
                .domain: ".qishui.com",
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE",
                .expires: Date().addingTimeInterval(
                    30 * 24 * 3600),
            ]) else { continue }
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                store.setCookie(httpCookie) {
                    continuation.resume()
                }
            }
            injected += 1
        }
        return injected
    }

    private func harvestCookies(
        sessionCookieNames: Set<String>
    ) async -> [String] {
        let store = WKWebsiteDataStore.default().httpCookieStore
        return await allCookies(store)
            .filter {
                $0.domain.hasSuffix("qishui.com")
                    && sessionCookieNames.contains($0.name)
                    && !$0.value.isEmpty
            }
            .map { "\($0.name)=\($0.value)" }
    }

    // MARK: - 初始化（sdk-glue → _SdkGlueInit →
    // bdms 就绪 → ttwid，同登录页口径；状态机在
    // 页面 JS，Swift 200ms 轮询 __sodaState）

    private func loadAndWaitReady(
        _ webView: WKWebView
    ) async throws -> String {
        webView.loadHTMLString(
            Self.pageHTML,
            baseURL: URL(string: "https://api.qishui.com/"))
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            let rawState = try? await webView
                .evaluateJavaScript("window.__sodaState||'boot'")
            let state = (rawState ?? nil) as? String ?? "boot"
            if state == "ready" {
                ready = true
                initFailure = nil
                let rawInfo = try? await webView
                    .evaluateJavaScript("window.__sodaInfo||''")
                let info = (rawInfo ?? nil) as? String ?? ""
                return "init=ready " + Self.sanitizeInfo(info)
            }
            if state.hasPrefix("err:") {
                throw SodaClient.SodaFailure(
                    code: Self.initErrorCode(state),
                    message: "汽水音乐本机签名初始化失败")
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw SodaClient.SodaFailure(
            code: -7102,
            message: "汽水音乐本机签名初始化超时")
    }

    private static func initErrorCode(_ state: String) -> Int {
        switch state {
        case "err:sdk-load": return -7101
        case "err:sdk-init": return -7106
        default: return -7102
        }
    }

    /// init 探针形状清洗：JS 侧只拼事件/码/键名，
    /// Swift 侧再过滤字符集并封顶，双保险不让
    /// 任何值进探针。
    private static func sanitizeInfo(_ info: String) -> String {
        let allowed = Set(
            "abcdefghijklmnopqrstuvwxyz"
            + "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
            + "=._+- ")
        let cleaned = String(
            info.filter { allowed.contains($0) }.prefix(220))
        return cleaned.isEmpty ? "ms=-" : cleaned
    }

    // MARK: - 页面上下文 fetch
    // JS 侧 AbortController 12 秒、Swift 侧 15 秒
    // 超时拆页、取消即抛（JS fetch 自行收尾，页面
    // 保留 warm）。status=0 是 JS 网络异常形状，
    // 不抛错、回 Resp 走 fail-next 分类，sign 形状
    // 一并定音。

    private func jsFetch(
        _ webView: WKWebView, url: String,
        headers: [String: String]
    ) async throws -> SodaWebSearchResult {
        let box = SodaWebSearchOnceBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<
                    SodaWebSearchResult, Error>) in
                box.install(continuation)
                webView.callAsyncJavaScript(
                    Self.fetchJS,
                    arguments: ["url": url, "headers": headers],
                    in: nil, in: .page
                ) { result in
                    switch result {
                    case .success(let value):
                        if let parsed = Self.parseFetchResult(
                            value) {
                            box.succeed(parsed)
                        } else {
                            box.fail(SodaClient.SodaFailure(
                                code: -7103,
                                message: "汽水音乐本机签名"
                                    + "请求异常"))
                        }
                    case .failure:
                        box.fail(SodaClient.SodaFailure(
                            code: -7103,
                            message: "汽水音乐本机签名请求异常"))
                    }
                }
                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 15_000_000_000)
                    box.fail(SodaClient.SodaFailure(
                        code: -7104,
                        message: "汽水音乐本机签名请求超时"))
                }
            }
        } onCancel: {
            box.fail(CancellationError())
        }
    }

    private static func parseFetchResult(
        _ value: Any
    ) -> SodaWebSearchResult? {
        guard let dict = value as? [String: Any] else {
            return nil
        }
        let status = (dict["status"] as? NSNumber)?.intValue ?? 0
        let rt = (dict["rt"] as? NSNumber)?.intValue ?? 0
        let params = Set(
            ((dict["params"] as? String) ?? "")
                .split(separator: ",").map(String.init))
        let signNames = [
            "msToken", "a_bogus", "X-Bogus",
            "_signature", "ms_token",
        ].filter { params.contains($0) }
        var signNote = "rt=\(rt) sign="
            + (signNames.isEmpty
                ? "none" : signNames.joined(separator: "+"))
        let jsError = (dict["err"] as? String) ?? ""
        if !jsError.isEmpty {
            let cleaned = String(
                jsError.filter { $0.isLetter }.prefix(24))
            signNote += " jserr="
                + (cleaned.isEmpty ? "err" : cleaned)
        }
        return SodaWebSearchResult(
            status: status,
            text: (dict["text"] as? String) ?? "",
            contentType: (dict["ct"] as? String) ?? "",
            signNote: signNote, initNote: nil,
            injectedCookies: 0, rotatedCookies: [])
    }

    /// 页面 fetch 体（callAsyncJavaScript 函数体，
    /// url/headers 为注入参数）：fetch 前清 resource
    /// timing，fetch 后读最终 URL 参数名（只名不值）
    /// 判 bdms 是否给 /luna 加签名参；不包装 fetch，
    /// bdms 环境与登录页同等干净。
    private static let fetchJS = #"""
    if (window.performance
        && performance.clearResourceTimings) {
      performance.clearResourceTimings();
    }
    var ctl = (window.AbortController
      ? new AbortController() : null);
    var timer = ctl
      ? setTimeout(function(){ ctl.abort(); }, 12000) : 0;
    function timingParams(){
      try {
        var entries = performance
          .getEntriesByType('resource');
        for (var i = entries.length - 1; i >= 0; i--) {
          var name = entries[i].name || '';
          if (name.indexOf('/search/') >= 0) {
            var names = [];
            new URL(name).searchParams
              .forEach(function(v, k){ names.push(k); });
            return {rt:1, params:names.join(',')};
          }
        }
      } catch (e) {}
      return {rt:0, params:''};
    }
    try {
      var opts = {method:'GET', headers:headers,
        credentials:'include', redirect:'follow'};
      if (ctl) opts.signal = ctl.signal;
      var r = await fetch(url, opts);
      var text = await r.text();
      if (timer) clearTimeout(timer);
      var t = timingParams();
      return {status:r.status, text:text,
        ct:(r.headers.get('content-type') || ''),
        rt:t.rt, params:t.params};
    } catch (e) {
      if (timer) clearTimeout(timer);
      var t2 = timingParams();
      return {status:0, text:'', ct:'',
        err:String((e && e.name) || 'err'),
        rt:t2.rt, params:t2.params};
    }
    """#

    /// 签名页 HTML：动态加载官方 sdk-glue →
    /// _SdkGlueInit（self aid/pageId 同登录实证值，
    /// bdms paths 在登录 ['/passport'] 基础上加
    /// '/luna'）→ 等 bdms.init 就绪 → ttwid
    /// check/register（同登录口径，失败不阻断）
    /// → ready。状态机写 window.__sodaState，
    /// ready 形状写 window.__sodaInfo（只事件/码/
    /// 键名，不记 cookie/token/签名值）。
    private static let pageHTML = #"""
    <!DOCTYPE html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    </head><body>
    <script>
    (function(){
    var t0=Date.now();
    window.__sodaState='boot';
    window.__sodaInfo='';
    function setState(s){window.__sodaState=s;}
    function zt(){return window.$SECURE_VERSION?1:0;}
    function bd(){var m=window._sdkGlueVersionMap;
      return (m&&m.bdmsVersion)?1:0;}
    function finishReady(ttwidCode){
      if(window.__sodaState==='ready')return;
      var keys='none';
      try{var ks=Object.keys(window.bdms||{});
        if(ks.length)keys=ks.slice(0,16).join('+');}catch(e){}
      var ck='none';
      try{var names=document.cookie.split(';')
        .map(function(p){return p.split('=')[0].trim();})
        .filter(function(n){return n;});
        if(names.length)ck=names.join('+').substring(0,80);
      }catch(e){}
      window.__sodaInfo='ms='+(Date.now()-t0)
        +' zt='+zt()+' bd='+bd()
        +' ttwid='+ttwidCode+' keys='+keys+' ck='+ck;
      setState('ready');
    }
    function fetchJSON(url,opts){
      opts=opts||{};
      opts.credentials='include';
      if(window.AbortController){
        var ctl=new AbortController();
        opts.signal=ctl.signal;
        setTimeout(function(){ctl.abort();},8000);
      }
      return fetch(url,opts).then(function(r){return r.json();});
    }
    function ttwid(){
      setState('ttwid');
      var body={aid:386088,service:'api.qishui.com',
        host:'https://api.qishui.com',unionHost:'',
        union:false,needFid:false,fid:'',
        migrate_priority:0};
      fetchJSON('https://api.qishui.com/ttwid/check/',
        {method:'POST',
         headers:{'Content-Type':'application/json'},
         body:JSON.stringify(body)})
      .then(function(j){
        if(j&&j.status_code>1001){
          body.migrate_info=j.migrate_info;
          return fetchJSON(
            'https://api.qishui.com/ttwid/register/',
            {method:'POST',
             headers:{'Content-Type':'application/json'},
             body:JSON.stringify(body)})
            .then(function(j2){
              finishReady(j2?j2.status_code:'?');});
        }
        finishReady(j?j.status_code:'?');
      })
      .catch(function(e){finishReady('err');});
    }
    function loadSdk(){
      setState('sdk-loading');
      var done=false;
      var script=document.createElement('script');
      script.charset='utf-8';
      script.src='https://lf-headquarters-speed.yhgfb-cn-static.com'
        +'/obj/rc-client-security/web/glue/1.0.0.36/sdk-glue.js';
      var timer=setTimeout(function(){
        if(done)return;done=true;
        setState('err:sdk-load');
      },20000);
      script.onload=function(){
        if(done)return;done=true;clearTimeout(timer);
        if(typeof window._SdkGlueInit!=='function'){
          setState('err:sdk-init');return;
        }
        setState('glue-init');
        try{
          window._SdkGlueInit({self:{aid:386088,pageId:24554},
            bdms:{aid:386088,paths:['/luna','/passport']}});
        }catch(e){
          setState('err:sdk-init');return;
        }
        setState('bdms-wait');
        var wait0=Date.now();
        (function waitBdms(){
          var loading=window._SdkGlueLoadingMap
            &&window._SdkGlueLoadingMap.bdms;
          if(window.bdms
              &&typeof window.bdms.init==='function'
              &&!loading){
            ttwid();return;
          }
          if(Date.now()-wait0>20000){
            setState('err:bdms-timeout');return;
          }
          setTimeout(waitBdms,100);
        })();
      };
      script.onerror=function(){
        if(done)return;done=true;clearTimeout(timer);
        setState('err:sdk-load');
      };
      document.head.appendChild(script);
    }
    loadSdk();
    })();
    </script>
    </body></html>
    """#
}
