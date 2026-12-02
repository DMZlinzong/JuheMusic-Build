import CommonCrypto
import Foundation
import SwiftUI
import UIKit
import WebKit

/// v98：汽水 auth-v6 passport 扫码登录——逐项复刻 Mineradio
/// 安卓版实现（decrypted/qishui-auth-v6.js +
/// qishui-qr-login.js + qishui-auth-v6/security_host.html），
/// 配方出处与偏差清单见 V98-NOTES.md 的保真表。
/// 与既有 QishuiClient 的关系：本文件只负责「取码 → 轮询 →
/// 拿到 session_cookie」；落盘 v99 起走
/// QishuiClient.adoptAuthV6PassportCookie（无条件先落盘、
/// /me 只作诊断，见 V99-NOTES）——v98 的 acceptWebLoginCookies
/// 网页口径验证把 passport 会话整段丢弃，已弃用本路；
/// QishuiClient 的收藏轮转由 jarPreferred 记接应。
/// v100：confirmed 但正文无 session_cookie 的补捞——
/// 顶层信封也查一遍、每发判读落持久探针、确认后先捞
/// 签名器 WKHTTPCookieStore、仍无则多轮询 4 发，
/// 设计与起因见 V100-NOTES.md。

// MARK: - 配置（.qishui-qr-login.json，字段名照 Min defaultConfig）

struct QishuiAuthV6Config: Codable {
    var deviceId: String = ""
    var installId: String = ""
    var verifyPortraitId: String = ""
    var computerName: String = ""
    var cookie: String = ""
    var msToken: String = ""
}

/// Min 的 readConfig / writeConfig：文件不存在或 JSON 坏
/// 都回默认配置；写盘为 pretty JSON。iOS 强制偏差：文件
/// 落 Application Support（Min 在 __dirname），文件名与
/// 字段名逐字不变。
final class QishuiAuthV6Runtime {
    static let shared = QishuiAuthV6Runtime()

    private var config: QishuiAuthV6Config
    private let lock = NSLock()

    private static var fileURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(".qishui-qr-login.json")
    }

    private init() {
        config = Self.readConfig()
    }

    private static func defaultConfig() -> QishuiAuthV6Config {
        // Min: computerName = os.hostname() || 'Windows-PC'。
        let host = ProcessInfo.processInfo.hostName
        var config = QishuiAuthV6Config()
        config.computerName = host.isEmpty ? "Windows-PC" : host
        return config
    }

    private static func readConfig() -> QishuiAuthV6Config {
        guard let data = try? Data(contentsOf: fileURL),
              var text = String(data: data, encoding: .utf8)
        else { return defaultConfig() }
        // Min: 读入先去 BOM（.replace(/^\uFEFF/, '')）。
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard let clean = text.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(
                QishuiAuthV6Config.self, from: clean)
        else { return defaultConfig() }
        return parsed
    }

    private static func writeConfig(_ value: QishuiAuthV6Config) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(value) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? data.write(to: fileURL)
    }

    /// Min 的 getConfig（回副本）。
    func getConfig() -> QishuiAuthV6Config {
        lock.lock()
        defer { lock.unlock() }
        return config
    }

    /// Min 的 updateConfig（合并后写盘）。
    func updateConfig(
        _ mutate: (inout QishuiAuthV6Config) -> Void
    ) -> QishuiAuthV6Config {
        lock.lock()
        defer { lock.unlock() }
        mutate(&config)
        Self.writeConfig(config)
        return config
    }
}

// MARK: - 请求与流程（qishui-auth-v6.js 逐函数对应）

struct QishuiAuthV6Identity {
    var deviceId: String
    var installId: String
    var verifyPortraitId: String
    var computerName: String
}

struct QishuiSignedRequest {
    var method: String
    var url: String
    var headers: [(String, String)]
    var body: String?
    var timeout: Int

    var headersDict: [String: String] {
        Dictionary(uniqueKeysWithValues: headers)
    }
}

struct QishuiAuthV6Error: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

enum QishuiAuthV6CheckOutcome {
    case confirmed
    case pending([String: Any])
    case mfa(decision: [String: Any], bizParams: [String: Any], raw: String)
    case rejected(raw: String)
}

enum QishuiAuthV6 {
    static let apiBase = "https://api.qishui.com"
    static let aid = "386088"
    static let appVersion = "3.5.2"
    static let sdkVersion = "2.4.13"
    static let verifySDKVersion = "1.0.29"
    static let secureSDKVersion = "3.3.5"
    static let bdmsVersion = "1.0.0.41"
    /// Min qishui-auth-v6.js 的 UA（SodaMusic/3.2.1）。
    static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) "
        + "SodaMusic/3.2.1 Chrome/136.0.7103.59 "
        + "Electron/36.4.0-rs.22.release.main.1 "
        + "TTElectron/36.4.0-rs.22.release.main.1 Safari/537.36"

    // MARK: 随机件（randomDigits / generateMsToken / trace）

    /// Min randomDigits(length, firstMax)：首位 1...firstMax，
    /// 其余 0...9。
    static func randomDigits(_ length: Int, firstMax: Int = 9) -> String {
        var value = String(Int.random(in: 1...firstMax))
        while value.count < length {
            value += String(Int.random(in: 0...9))
        }
        return value
    }

    static func randomHex(byteCount: Int) -> String {
        (0..<byteCount).map {
            _ in String(format: "%02x", UInt8.random(in: 0...255))
        }.joined()
    }

    /// Min generateMsToken：32 随机字节 → base64 → 去非
    /// 字母数字 → 截 64。
    static func generateMsToken() -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let base64 = Data(bytes).base64EncodedString()
        let alnum = base64.filter { $0.isLetter || $0.isNumber }
        return String(alnum.prefix(64))
    }

    static func md5UpperHex(_ string: String) -> String {
        let data = Data(string.utf8)
        var digest = [UInt8](
            repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(
                buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: 身份（ensureIdentity）

    static func ensureIdentity() -> QishuiAuthV6Identity {
        let runtime = QishuiAuthV6Runtime.shared
        var config = runtime.getConfig()
        var patched = false
        if config.deviceId.isEmpty {
            config.deviceId = randomDigits(16, firstMax: 8)
            patched = true
        }
        if config.installId.isEmpty {
            config.installId = randomDigits(15, firstMax: 8)
            patched = true
        }
        if config.verifyPortraitId.isEmpty {
            // Min: crypto.randomUUID() + '.login'。
            config.verifyPortraitId =
                UUID().uuidString.lowercased() + ".login"
            patched = true
        }
        if config.computerName.isEmpty {
            // Min: os.hostname() || 'Android-Device'。
            let host = ProcessInfo.processInfo.hostName
            config.computerName = host.isEmpty ? "Android-Device" : host
            patched = true
        }
        if patched {
            let snapshot = config
            runtime.updateConfig { $0 = snapshot }
        }
        let current = runtime.getConfig()
        return QishuiAuthV6Identity(
            deviceId: current.deviceId,
            installId: current.installId,
            verifyPortraitId: current.verifyPortraitId,
            computerName: current.computerName)
    }

    // MARK: 参数与头（commonParams / requestHeaders）

    /// Min commonParams 的对象插入序逐项照抄（含
    /// request_host 的字面值 'app%3A%2F%2Fresources'——
    /// 经 URLSearchParams 编码后与 Min 的线上形态一致）。
    static func commonParams(
        identity: QishuiAuthV6Identity,
        msToken: String,
        bizTraceID: String
    ) -> [(String, String)] {
        [
            ("passport_jssdk_version", sdkVersion),
            ("passport_jssdk_type", "normal"),
            ("is_from_ttaccountsdk", "1"),
            ("aid", aid),
            ("language", "zh"),
            ("account_sdk_source", "web"),
            ("p_js_v", sdkVersion),
            ("p_js_t", "pro"),
            ("p_zt", secureSDKVersion),
            ("p_ver", verifySDKVersion),
            ("request_host", "app%3A%2F%2Fresources"),
            ("p_bd", bdmsVersion),
            ("biz_trace_id", bizTraceID),
            ("is_new_login", "1"),
            ("is_from_iesaccountsaas", "1"),
            ("device_id", identity.deviceId),
            ("install_id", identity.installId),
            ("did", identity.deviceId),
            ("iid", identity.installId),
            ("device_platform", "PC"),
            ("version_code", appVersion),
            ("msToken", msToken),
        ]
    }

    /// Min requestHeaders：x-tt-trace-id =
    /// '00-' + 16 字节 hex + '-' + 同 hex 前 16 字符 + '-01'。
    static func requestHeaders(
        identity: QishuiAuthV6Identity,
        bizTraceID: String
    ) -> [(String, String)] {
        let trace = randomHex(byteCount: 16)
        return [
            ("Accept", "application/json, text/javascript"),
            ("User-Agent", userAgent),
            ("x-tt-passport-verify-portrait", identity.verifyPortraitId),
            ("x-tt-passport-trace-id", bizTraceID),
            ("x-tt-trace-id",
             "00-" + trace + "-" + String(trace.prefix(16)) + "-01"),
        ]
    }

    // MARK: 表单编码（URLSearchParams 口径）

    /// JS URLSearchParams 的序列化：空格 → '+'，其余按
    /// application/x-www-form-urlencoded 百分号编码
    /// （仅 [A-Za-z0-9*-._] 直通）。
    static func formEncode(_ value: String) -> String {
        var result = ""
        for byte in value.utf8 {
            switch byte {
            case 0x20:
                result += "+"
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A,
                 0x2A, 0x2D, 0x2E, 0x5F:
                result += String(
                    decoding: [byte], as: UTF8.self)
            default:
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    static func formBody(_ pairs: [(String, String)]) -> String {
        pairs.map { formEncode($0.0) + "=" + formEncode($0.1) }
            .joined(separator: "&")
    }

    static func urlWithParams(
        path: String, params: [(String, String)]
    ) -> String {
        apiBase + path + "?" + formBody(params)
    }

    // MARK: 取码（getQrCode 的请求构造 + 回包判读）

    /// Min getQrCode 的请求对象（iOS 偏差：不走 Node
    /// https，改经 security_host 的 __qishuiRequest 签名
    /// 桥发出——即 Min buildCheckQrConnectPayload 注释所
    /// 说的「前端签名桥接」通道；请求本身逐项不变）。
    static func buildGetQrCodeRequest() -> QishuiSignedRequest {
        let identity = ensureIdentity()
        let msToken = generateMsToken()
        let bizTraceID = randomHex(byteCount: 4)
        var params = commonParams(
            identity: identity, msToken: msToken,
            bizTraceID: bizTraceID)
        params.append(("next", apiBase))
        params.append(("need_logo", "false"))
        params.append(("need_short_url", "false"))
        return QishuiSignedRequest(
            method: "GET",
            url: urlWithParams(
                path: "/passport/web/get_qrcode/", params: params),
            headers: requestHeaders(
                identity: identity, bizTraceID: bizTraceID),
            body: nil,
            timeout: 30000)
    }

    /// Min officialScanUrl：从 qrcode_index_url 摘 token，
    /// 拼 bff-pc 的 scan_login 地址（os=Windows +
    /// computer_name），整体把 '+' 换 '%20'。
    static func officialScanUrl(
        indexUrl: String, computerName: String
    ) throws -> String {
        guard let components = URLComponents(string: indexUrl),
              let token = components.queryItems?
                .first(where: { $0.name == "token" })?.value,
              !token.isEmpty
        else {
            throw QishuiAuthV6Error(
                message: "qrcode_index_url 缺少 token")
        }
        let target = "https://bff-pc.qishui.com/light/invoke/scan_login"
            + "?token=" + formEncode(token)
            + "&os=Windows"
            + "&computer_name=" + formEncode(computerName)
        return target.replacingOccurrences(of: "+", with: "%20")
    }

    /// Min getQrCode 的回包判读 + qishui-qr-login.js
    /// createQrCode 的完整性门槛（token 与码址缺一即
    /// QISHUI_QR_PAYLOAD_INCOMPLETE）。iOS 偏差：Min 用
    /// QRCode.toDataURL 把 scan_url 渲成图；此处回
    /// scanUrl 交 CoreImage 渲染（LoginService.makeQRCode）。
    static func parseGetQrCodeResponse(
        httpStatus: Int, body: String
    ) throws -> (token: String, scanUrl: String) {
        if httpStatus < 200 || httpStatus >= 400 {
            throw QishuiAuthV6Error(
                message: "汽水二维码接口 HTTP \(httpStatus): "
                    + String(body.prefix(300)))
        }
        guard let envelope = QishuiJSON.parse(Data(body.utf8))
        else {
            throw QishuiAuthV6Error(
                message: "汽水二维码接口返回了无效 JSON: "
                    + String(body.prefix(200)))
        }
        let data = QishuiJSON.obj(envelope, "data")
        let message = QishuiJSON.str(envelope, "message")
        let errorCode = QishuiJSON.num(data, "error_code")
        guard message == "success", errorCode == 0 else {
            var description = QishuiJSON.str(data, "description")
            if description.isEmpty { description = message }
            throw QishuiAuthV6Error(
                message: "二维码生成失败: code=\(errorCode) "
                    + description)
        }
        let token = QishuiJSON.str(data, "token")
        let indexUrl = QishuiJSON.str(data, "qrcode_index_url")
        guard !token.isEmpty, !indexUrl.isEmpty else {
            throw QishuiAuthV6Error(
                message: "QISHUI_QR_PAYLOAD_INCOMPLETE")
        }
        let scanUrl = try officialScanUrl(
            indexUrl: indexUrl,
            computerName: ensureIdentity().computerName)
        return (token, scanUrl)
    }

    // MARK: 轮询（buildCheckQrConnectPayload / 处理回包）

    /// Min buildCheckQrConnectPayload 逐项：commonParams
    /// 进 query；body 六字段序不变；x-ss-stub =
    /// MD5(body) 大写 hex；timeout 30000。
    static func buildCheckQrConnectPayload(
        token: String
    ) -> QishuiSignedRequest {
        buildCheckRequest(token: token, resend: false, bizParams: [:])
    }

    /// Min checkQrConnectResend：query 尾加 isResend=true，
    /// body 合并 biz_params（对象值 JSON 串化、余者字串化）。
    static func buildCheckQrConnectResendPayload(
        token: String, bizParams: [String: Any]
    ) -> QishuiSignedRequest {
        buildCheckRequest(token: token, resend: true, bizParams: bizParams)
    }

    private static func buildCheckRequest(
        token: String, resend: Bool, bizParams: [String: Any]
    ) -> QishuiSignedRequest {
        let identity = ensureIdentity()
        let msToken = generateMsToken()
        let bizTraceID = randomHex(byteCount: 4)
        var params = commonParams(
            identity: identity, msToken: msToken,
            bizTraceID: bizTraceID)
        if resend {
            params.append(("isResend", "true"))
        }
        var bodyPairs: [(String, String)] = [
            ("need_logo", "false"),
            ("need_short_url", "false"),
            ("is_frontier", "true"),
            ("token", token),
            ("is_new_login", "1"),
            ("next", apiBase),
        ]
        if resend {
            for (key, value) in bizParams {
                bodyPairs.append((key, bizParamValue(value)))
            }
        }
        let body = formBody(bodyPairs)
        var headers = requestHeaders(
            identity: identity, bizTraceID: bizTraceID)
        headers.append(
            ("Content-Type", "application/x-www-form-urlencoded"))
        headers.append(("x-ss-stub", md5UpperHex(body)))
        return QishuiSignedRequest(
            method: "POST",
            url: urlWithParams(
                path: "/passport/web/check_qrconnect/",
                params: params),
            headers: headers,
            body: body,
            timeout: 30000)
    }

    /// Min 的 biz_params 合并口径：对象 → JSON.stringify，
    /// 其余 → String(value)。
    static func bizParamValue(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let flag = value as? Bool {
            return flag ? "true" : "false"
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(
            withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: value)
    }

    // MARK: 轮询探针（v100）

    /// v100：poll 判读探针的 UserDefaults 键——逐发
    /// 累积不覆盖，扫码页状态行下方小字显示最近
    /// 300 字符，完整内容留 UserDefaults 供判读。
    static let pollProbeDefaultsKey = "qishui.authv6.pollProbe"

    static var pollProbeText: String {
        UserDefaults.standard.string(
            forKey: pollProbeDefaultsKey) ?? ""
    }

    static func appendPollProbe(_ line: String) {
        UserDefaults.standard.set(
            pollProbeText + line + "\n",
            forKey: pollProbeDefaultsKey)
    }

    /// Min processCheckQrConnectResponse + checkQrConnect
    /// 的 HTTP/JSON 错误口径：成功条件逐字——
    /// error_code==0 且（status=='3' 或 'confirmed' 或带
    /// session_cookie）；带 session_cookie 时按 Min 的
    /// 拼接口径并进 config.cookie。2046 先分流 MFA
    /// （extractMfaDecision / extractBizParams）。
    static func processCheckQrConnectResponse(
        httpStatus: Int, body: String, resend: Bool = false
    ) throws -> QishuiAuthV6CheckOutcome {
        let label = resend ? "汽水扫码检查重发" : "汽水扫码检查"
        if httpStatus < 200 || httpStatus >= 400 {
            throw QishuiAuthV6Error(
                message: "\(label) HTTP \(httpStatus): "
                    + String(body.prefix(300)))
        }
        guard let envelope = QishuiJSON.parse(Data(body.utf8))
        else {
            throw QishuiAuthV6Error(
                message: "\(label)返回了无效 JSON: "
                    + String(body.prefix(200)))
        }
        let data = QishuiJSON.obj(envelope, "data")
        let errorCode = QishuiJSON.num(data, "error_code")
        let status = QishuiJSON.str(data, "status")
        // v100：正文 data 没有时顶层信封再查一遍
        // session_cookie（服务器对已授权 device_id 的
        // 下发位置不稳，见 V100-NOTES）。
        var sessionCookie = QishuiJSON.str(data, "session_cookie")
        if sessionCookie.isEmpty {
            sessionCookie = QishuiJSON.str(envelope, "session_cookie")
        }
        // v100：每发判读摘要逐发落持久探针（解析成功
        // 后、任何分支返回前；扫码页小字显示）。
        let topKeys = envelope.keys.sorted()
            .joined(separator: ",")
        let dataKeys = data.keys.sorted()
            .joined(separator: ",")
        // v109：redirect 主机探针——只读既有字段
        // data.redirect_url 的 host（不记路径与参数；
        // 无字段 / 不成 URL / 无 host 记 redir=-），
        // 判读逻辑零改动（见 V109-NOTES）。
        let redirectValue = QishuiJSON.str(
            data, "redirect_url")
        let redirectHost = redirectValue.isEmpty
            ? "-"
            : (URL(string: redirectValue)?.host ?? "-")
        appendPollProbe(
            "码\(errorCode) 状态\(status) "
                + "有cookie\(sessionCookie.isEmpty ? 0 : 1) "
                + "字节\(body.utf8.count) "
                + "顶键[\(topKeys)] 数键[\(dataKeys)]"
                + " redir=\(redirectHost)")
        if errorCode == 2046,
           let decision = extractMfaDecision(envelope) {
            return .mfa(
                decision: decision,
                bizParams: extractBizParams(envelope),
                raw: body)
        }
        if errorCode == 0,
           status == "3" || status == "confirmed"
            || !sessionCookie.isEmpty {
            if !sessionCookie.isEmpty {
                // Min：existing + (existing ? '; ' : '')
                // + session_cookie，并回 config。
                let existing =
                    QishuiAuthV6Runtime.shared.getConfig().cookie
                let merged = existing
                    + (existing.isEmpty ? "" : "; ")
                    + sessionCookie
                QishuiAuthV6Runtime.shared.updateConfig {
                    $0.cookie = merged
                }
            }
            return .confirmed
        }
        if errorCode != 0 {
            // iOS 偏差：Min 的单发 API 只把信封回给调用
            // 方、无停轮口径；本页须有终局——非 0 码停
            // 轮并把回包原文留在状态行（见 V98-NOTES）。
            return .rejected(raw: body)
        }
        return .pending(envelope)
    }

    /// Min extractMfaDecision：envelope 与 data 合并
    /// （data 覆顶层）、去 data 键、verify_portrait_id
    /// 缺失时补身份里的值；非 2046 回 nil。
    static func extractMfaDecision(
        _ envelope: [String: Any]
    ) -> [String: Any]? {
        let data = QishuiJSON.obj(envelope, "data")
        guard QishuiJSON.num(data, "error_code") == 2046
        else { return nil }
        var decision = envelope
        for (key, value) in data { decision[key] = value }
        decision.removeValue(forKey: "data")
        if QishuiJSON.str(decision, "verify_portrait_id").isEmpty {
            decision["verify_portrait_id"] =
                ensureIdentity().verifyPortraitId
        }
        return decision
    }

    /// Min extractBizParams：data.biz_params 为串则
    /// JSON.parse（失败回空），为对象直接用，其余回空。
    static func extractBizParams(
        _ envelope: [String: Any]
    ) -> [String: Any] {
        let data = QishuiJSON.obj(envelope, "data")
        guard let raw = data["biz_params"] else { return [:] }
        if let dict = raw as? [String: Any] { return dict }
        if let text = raw as? String,
           let parsed = QishuiJSON.parse(Data(text.utf8)) {
            return parsed
        }
        return [:]
    }

    /// session_cookie 串 → 扁平字典（Min 的 config.cookie
    /// 是整串；v99 落盘时经 adoptAuthV6PassportCookie 的
    /// dict 参进候选制，整串本体另以 jar 参整存）。
    static func parseCookieString(
        _ cookie: String
    ) -> [String: String] {
        var result: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            let trimmed = part.trimmingCharacters(
                in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=")
            else { continue }
            let name = String(trimmed[..<eq])
                .trimmingCharacters(in: .whitespaces)
            let value = String(
                trimmed[trimmed.index(after: eq)...])
            if !name.isEmpty { result[name] = value }
        }
        return result
    }
}

// MARK: - 签名器（security_host.html + 官方 sdk-glue/bdms）

/// 隐藏 WKWebView 签名器：加载 Min 的 security_host.html
/// （_SdkGlueInit 配置、__qishuiRequest /
/// __qishuiSecondVerify 桥、桌面指纹字段全在页内逐字
/// 保留），四个脚本文件（react / react-dom / bdms /
/// sdk-glue）以 WKUserScript 在 document-start 注入
/// .page 世界——iOS 强制偏差（Min 在 Android 用
/// file:///android_asset 页 + 相对 src 加载），页的
/// baseURL 设为 https://api.qishui.com/ 使页内 XHR 与
/// passport 同源（WKWebView 无 file 源跨域放行开关）。
@MainActor
final class QishuiSignerStore: ObservableObject {
    let webView: WKWebView

    init() {
        let controller = WKUserContentController()
        for name in ["react", "react-dom", "bdms", "sdk-glue"] {
            if let url = Bundle.main.url(
                    forResource: name, withExtension: "js"),
               let source = try? String(
                    contentsOf: url, encoding: .utf8) {
                controller.addUserScript(WKUserScript(
                    source: source,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true,
                    in: .page))
            }
        }
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        webView = WKWebView(
            frame: .zero, configuration: configuration)
        // XHR 不能自设 User-Agent 头：以 customUserAgent
        // 把 WebView 的 UA 对齐 Min requestHeaders 的 UA。
        webView.customUserAgent = QishuiAuthV6.userAgent
        if let hostURL = Bundle.main.url(
                forResource: "security_host",
                withExtension: "html"),
           let html = try? String(
                contentsOf: hostURL, encoding: .utf8) {
            webView.loadHTMLString(
                html, baseURL: URL(string: "https://api.qishui.com/"))
        }
    }

    /// 等签名桥就位：Min 的 host 页不暴露 ready 标志，
    /// 这里轮询 __qishuiRequest 是否为函数（上限约 15 秒，
    /// 超时也放行让请求本身报错、状态行留原文）。
    func waitUntilReady() async {
        for _ in 0..<60 {
            if Task.isCancelled { return }
            let ready = try? await callJS(
                "return typeof window.__qishuiRequest "
                    + "=== 'function';",
                arguments: [:])
            if (ready as? Bool) == true { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// 经 __qishuiRequest 发一发签名请求（bdms 在页内
    /// 拦截 XHR 注入签名），回 (HTTP 状态, 回包原文)。
    func request(
        _ request: QishuiSignedRequest
    ) async throws -> (status: Int, body: String) {
        var payload: [String: Any] = [
            "method": request.method,
            "url": request.url,
            "headers": request.headersDict,
            "timeout": request.timeout,
        ]
        if let body = request.body {
            payload["body"] = body
        } else {
            payload["body"] = NSNull()
        }
        let result = try await callJS(
            "return await window.__qishuiRequest(request);",
            arguments: ["request": payload])
        guard let dict = result as? [String: Any] else {
            throw QishuiAuthV6Error(
                message: "签名桥回包形状异常")
        }
        let status = (dict["status"] as? NSNumber)?.intValue ?? 0
        let body = dict["body"] as? String ?? ""
        return (status, body)
    }

    /// 经 __qishuiSecondVerify 跑官方二次验证（host 页内
    /// 实现逐字保留，含 pack_verify_ways_data 展开与
    /// ucWebSecondVerify 驱动）；MFA 时本 WebView 会被
    /// 展开到全页供用户操作。
    func secondVerify(
        decision: [String: Any]
    ) async throws -> Any? {
        try await callJS(
            "return await window.__qishuiSecondVerify(decision, {});",
            arguments: ["decision": decision])
    }

    /// v100：捞本 WebView 自己的 cookie 罐——页内
    /// XHR 读不到 Set-Cookie（forbidden header），但
    /// 同源响应的 Set-Cookie 会被 WKWebView 收进
    /// httpCookieStore，passport 确认后的会话 cookie
    /// 可能只落在这里。取罐口径照 callJS 的
    /// continuation 式，不新发明并发方式。
    func harvestCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore
                .httpCookieStore.getAllCookies { cookies in
                    continuation.resume(returning: cookies)
                }
        }
    }

    /// v107：redirect 补捞——用与本签名器**同一**
    /// websiteDataStore 的临时 WKWebView 加载给定
    /// URL，等主帧导航结束或 8 秒超时即返回（成败
    /// 不抛）：跳转链上的 Set-Cookie 由 WebKit 直接
    /// 落进共享 httpCookieStore，随后 harvestCookies
    /// 即可捞到。不用签名器自己的 webView 导航：它
    /// 承载签名桥 host 页，导航走开 __qishuiRequest
    /// 就没了；签名器亦无现成 load 方法（只有 init
    /// 的 loadHTMLString）。等待口径见 QishuiNavi-
    /// gationWaiter。
    func followRedirect(_ url: URL) async {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore =
            webView.configuration.websiteDataStore
        let temp = WKWebView(
            frame: .zero, configuration: configuration)
        temp.customUserAgent = QishuiAuthV6.userAgent
        let waiter = QishuiNavigationWaiter()
        temp.navigationDelegate = waiter
        await waiter.load(temp, url: url)
        temp.stopLoading()
        temp.navigationDelegate = nil
    }

    private func callJS(
        _ functionBody: String, arguments: [String: Any]
    ) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript(
                functionBody,
                arguments: arguments,
                in: nil,
                in: .page
            ) { result in
                switch result {
                case .success(let value):
                    continuation.resume(returning: value)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// v107：一次性导航等待器——主帧 didFinish / 任一
/// didFail / 8 秒超时，先到者恢复续体（NSLock 保证
/// 只恢复一次）。供 followRedirect 的临时 WebView 用。
private final class QishuiNavigationWaiter: NSObject,
    WKNavigationDelegate {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    func load(_ webView: WKWebView, url: URL) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            webView.load(URLRequest(url: url))
            Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                self.resumeOnce()
            }
        }
    }

    private func resumeOnce() {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    func webView(
        _ webView: WKWebView, didFinish navigation: WKNavigation!
    ) {
        resumeOnce()
    }

    func webView(
        _ webView: WKWebView, didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        resumeOnce()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        resumeOnce()
    }
}

private struct QishuiSignerWebView: UIViewRepresentable {
    let store: QishuiSignerStore

    func makeUIView(context: Context) -> WKWebView {
        store.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 扫码登录页

struct QishuiAuthV6LoginView: View {
    @StateObject private var signer = QishuiSignerStore()
    @Environment(\.dismiss) private var dismiss
    @State private var statusText = "正在启动汽水签名器…"
    @State private var pollProbeDisplay = ""
    @State private var qrImage: UIImage?
    @State private var mfaActive = false
    @State private var flowTask: Task<Void, Never>?
    /// v108：confirmed 已接管标志——置位即停轮，防收尾
    /// 与轮询竞态（见 beginFinish）。
    @State private var confirmedHandled = false
    /// v108：收尾专用非结构化 Task——onDisappear /
    /// 「关闭」只取消 flowTask，绝不取消它：页面拆了
    /// confirmAndFinish 照常跑完落盘（见 V108-NOTES）。
    @State private var finishTask: Task<Void, Never>?
    /// v109：网页登录（备用）入口——设置页「网页登录」
    /// 按钮只在 passport 未登录时出现，登录态下实验
    /// 入口不可达；本页加一入口打开同一
    /// QishuiWebLoginView（见 V109-NOTES）。
    @State private var showWebLoginFallback = false

    var body: some View {
        NavigationStack {
            ZStack {
                QishuiSignerWebView(store: signer)
                    .frame(
                        maxWidth: mfaActive ? .infinity : 2,
                        maxHeight: mfaActive ? .infinity : 2)
                    .opacity(mfaActive ? 1 : 0.01)
                    .allowsHitTesting(mfaActive)
                if !mfaActive {
                    VStack(spacing: 16) {
                        if let qrImage {
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 240, height: 240)
                            Text("用汽水音乐 App 扫一扫确认登录")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                        }
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                        if !pollProbeDisplay.isEmpty {
                            Text(pollProbeDisplay)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .textSelection(.enabled)
                        }
                        Button("重新取码") { start() }
                        // v109：网页登录（备用）——打开
                        // 官方网页登录页现登现收整罐
                        //（实验路，见 V109-NOTES）。
                        // v110：先清仓再开页——持久仓里的
                        // 旧网页会话会让页面进页即验证自关
                        //（见 V110-NOTES）；清完才置呈现
                        // 标志，页面以未登录态打开。
                        Button("网页登录（备用）") {
                            Task {
                                await Self
                                    .clearWebLoginCookies()
                                showWebLoginFallback = true
                            }
                        }
                        .font(.caption)
                    }
                    .padding()
                }
            }
            .sheet(isPresented: $showWebLoginFallback) {
                // v110：收割模式打开（不自关，见
                // V110-NOTES）。
                QishuiWebLoginView(harvestMode: true)
            }
            .navigationTitle("汽水扫码登录")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        flowTask?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .onAppear {
            if flowTask == nil {
                flowTask = Task {
                    // v108：进页先自愈——config 里若停着
                    // 未落盘的整串（上轮收尾被竞态打断），
                    // 直接 adopt，不必再扫（见
                    // healAdoptIfNeeded）；未命中才取码。
                    if await healAdoptIfNeeded() { return }
                    await runFlow()
                }
            }
        }
        .onDisappear { flowTask?.cancel() }
    }

    private func start() {
        flowTask?.cancel()
        confirmedHandled = false
        qrImage = nil
        statusText = "正在启动汽水签名器…"
        syncPollProbe()
        flowTask = Task { await runFlow() }
    }

    /// v110：打开备用网页登录前清仓——WKWebsiteDataStore
    /// .default() 持久仓里留着的旧网页会话 cookie 会让
    /// QishuiWebLoginView 进页 2.5 秒自动 check 检出
    /// 会话键、被 /me 口径认过后自关，新鲜登录根本没机
    /// 会发生（见 V110-NOTES）。只清 douyin.com /
    /// qishui.com 两系域（与收割口径同域），其余域一律
    /// 不动（网易 / QQ 的网页登录态在别的域上）。逐枚
    /// delete 全 await 完，调用方才置呈现标志。
    private static func clearWebLoginCookies() async {
        let cookieStore = WKWebsiteDataStore.default()
            .httpCookieStore
        let all: [HTTPCookie] =
            await withCheckedContinuation { continuation in
                cookieStore.getAllCookies {
                    continuation.resume(returning: $0)
                }
            }
        for cookie in all
        where cookie.domain.contains("douyin.com")
            || cookie.domain.contains("qishui.com") {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<
                    Void, Never
                >) in
                cookieStore.delete(cookie) {
                    continuation.resume()
                }
            }
        }
    }

    /// v108：取消类错误一律良性——CancellationError
    /// 或 NSURLErrorDomain -999（NSURLErrorCancelled，
    /// 在途请求被页面拆除 / 后台任务取消带走）：绝不
    /// 置失败状态、绝不弹未完成类提示（设备实证：确
    /// 认后一发在途 check 被 -999 取消曾误报「扫码未
    /// 完成」并打断收尾）。
    private static func isBenignCancellation(
        _ error: Error
    ) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            && nsError.code == NSURLErrorCancelled
    }

    /// v108：confirmed 接管——先置标志停轮，再把收尾
    /// 启进独立非结构化 Task（finishTask）：轮询所在
    /// flowTask 此后被取消 / 页面被拆都不牵连落盘。
    private func beginFinish(token: String, lastRaw: String) {
        guard !confirmedHandled else { return }
        confirmedHandled = true
        finishTask = Task {
            await confirmAndFinish(
                token: token, lastRaw: lastRaw)
        }
    }

    /// v108：会话值指纹——与 QishuiClient 的
    /// sessionFingerprint 口径逐字同（SHA-256 前 4
    /// 位 + 「·」+ 长度），只供自愈对账，绝不记原值。
    private static func sessionFingerprintText(
        _ value: String?
    ) -> String {
        guard let value, !value.isEmpty else { return "-" }
        let hex = SHA256.hex(of: value)
        return "s=\(hex.prefix(4))·\(value.count)"
    }

    /// v108：进页自愈——config.cookie 含会话类名且
    /// 其 sessionid 指纹与已存 passport 罐不同（上轮
    /// 整串已到手却没落盘的定版现场），直接走既有
    /// finishLogin 同口径 adopt（拼候选 + 无条件落
    /// 盘 + adopt 内自动重试一气呵成，不复制逻辑），
    /// 探针记「自愈adopt」。命中回 true（调用方不再
    /// 取码）；config 空 / 无会话名 / 指纹相同（已落
    /// 盘的正常态）回 false。
    private func healAdoptIfNeeded() async -> Bool {
        let cookie =
            QishuiAuthV6Runtime.shared.getConfig().cookie
        guard !cookie.isEmpty else { return false }
        let dict = QishuiAuthV6.parseCookieString(cookie)
        guard Self.sessionCookieNames.contains(where: {
            !(dict[$0] ?? "").isEmpty
        }) else { return false }
        let configSessionID = [dict["sessionid"],
                               dict["sessionid_ss"]]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        guard let configSessionID else { return false }
        let storedSessionID = QishuiClient.shared
            .passportCookie.map {
                let stored = QishuiAuthV6
                    .parseCookieString($0)
                return [stored["sessionid"],
                        stored["sessionid_ss"]]
                    .compactMap { $0 }
                    .first { !$0.isEmpty } ?? ""
            } ?? ""
        guard Self.sessionFingerprintText(configSessionID)
                != Self.sessionFingerprintText(
                    storedSessionID)
        else { return false }
        QishuiAuthV6.appendPollProbe("自愈adopt")
        syncPollProbe()
        await finishLogin()
        return true
    }

    /// v100：探针显示同步——完整内容在 UserDefaults
    /// （键 qishui.authv6.pollProbe），页上只显示
    /// 最近 300 字符。
    private func syncPollProbe() {
        pollProbeDisplay = String(
            QishuiAuthV6.pollProbeText.suffix(300))
    }

    private func runFlow() async {
        await signer.waitUntilReady()
        if Task.isCancelled { return }
        // v106：新一轮取码起点去残留——构造取码请求
        // 前先剔 config.cookie 里的会话四名，防上一轮
        // 合并串在本轮继续垫底（poll 拼入新 session_
        // cookie 后，残留旧值仍可能经捞罐/parse 盖人）。
        Self.stripSessionCookiesFromConfig()
        // v107：strip 后 cookie 为空（退出/首登态）时
        // 换一对新设备身份再取码（见 rotateDeviceIden-
        // tityIfCookieEmpty），扮首次登录逼正文下发整串。
        Self.rotateDeviceIdentityIfCookieEmpty()
        do {
            let request = QishuiAuthV6.buildGetQrCodeRequest()
            let response = try await signer.request(request)
            let qr = try QishuiAuthV6.parseGetQrCodeResponse(
                httpStatus: response.status, body: response.body)
            guard let image = LoginService.makeQRCode(
                from: qr.scanUrl) else {
                statusText = "二维码生成失败，请重试"
                return
            }
            qrImage = image
            statusText = "等待扫码…"
            await pollLoop(token: qr.token)
        } catch {
            // v108：取消类错误（含 -999）良性收尾，
            // 不置失败状态。
            if Self.isBenignCancellation(error) { return }
            if !Task.isCancelled {
                statusText = error.localizedDescription
            }
        }
    }

    /// 轮询节奏是 iOS 偏差：Min 的解密源码只有单发
    /// checkQrConnect（无循环间隔），本页每 2.5 秒一发；
    /// 停轮条件照 Min 的成功口径与错误抛出（见
    /// processCheckQrConnectResponse）。
    private func pollLoop(token: String) async {
        while !Task.isCancelled && !confirmedHandled {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if Task.isCancelled || confirmedHandled {
                return
            }
            do {
                let payload =
                    QishuiAuthV6.buildCheckQrConnectPayload(
                        token: token)
                let response = try await signer.request(payload)
                if confirmedHandled { return }
                let outcome =
                    try QishuiAuthV6.processCheckQrConnectResponse(
                        httpStatus: response.status,
                        body: response.body)
                syncPollProbe()
                switch outcome {
                case .confirmed:
                    // v108：先置标志停轮，收尾移交独立
                    // Task（见 beginFinish）——本轮询的
                    // Task 被取消不再连带打断落盘。
                    beginFinish(
                        token: token, lastRaw: response.body)
                    return
                case .mfa(let decision, let bizParams, let raw):
                    // 2046：回包原文先逐字留在状态行，再
                    // 展开签名器跑官方二次验证。
                    statusText = raw
                    await runSecondVerify(
                        token: token, decision: decision,
                        bizParams: bizParams)
                    return
                case .rejected(let raw):
                    statusText = raw
                    return
                case .pending(let envelope):
                    statusText = pendingText(envelope)
                }
            } catch {
                // v108：取消类错误（含在途请求被 -999
                // 取消）良性收尾——不置失败状态、不
                // 上报未完成；其余错误逐字旧口径。
                if Self.isBenignCancellation(error) {
                    return
                }
                if !Task.isCancelled {
                    statusText = error.localizedDescription
                }
                return
            }
        }
    }

    private func pendingText(_ envelope: [String: Any]) -> String {
        let data = QishuiJSON.obj(envelope, "data")
        let status = QishuiJSON.str(data, "status")
        let description = QishuiJSON.str(data, "description")
        if !description.isEmpty { return description }
        return status.isEmpty
            ? "等待扫码…" : "等待扫码（status=\(status)）"
    }

    /// MFA 后照 Min checkQrConnectResend 重发一轮：先经
    /// host 页 __qishuiSecondVerify 完成官方验证，成功
    /// （result.status == true）才带 biz_params 重发。
    private func runSecondVerify(
        token: String,
        decision: [String: Any],
        bizParams: [String: Any]
    ) async {
        mfaActive = true
        do {
            let result = try await signer.secondVerify(
                decision: decision)
            mfaActive = false
            guard let dict = result as? [String: Any],
                  (dict["status"] as? Bool) == true else {
                statusText = "二次验证未完成："
                    + QishuiAuthV6.bizParamValue(result ?? "nil")
                return
            }
            statusText = "二次验证完成，正在确认登录…"
            let payload =
                QishuiAuthV6.buildCheckQrConnectResendPayload(
                    token: token, bizParams: bizParams)
            let response = try await signer.request(payload)
            let outcome =
                try QishuiAuthV6.processCheckQrConnectResponse(
                    httpStatus: response.status,
                    body: response.body,
                    resend: true)
            syncPollProbe()
            switch outcome {
            case .confirmed:
                // v108：同 pollLoop——置标志停轮 + 收尾
                // 移交独立 Task，不在本 Task 内联跑。
                beginFinish(
                    token: token, lastRaw: response.body)
            case .mfa(_, _, let raw):
                statusText = raw
            case .rejected(let raw):
                statusText = raw
            case .pending(let envelope):
                statusText = pendingText(envelope)
            }
        } catch {
            mfaActive = false
            // v108：取消类错误（含 -999）良性收尾。
            if Self.isBenignCancellation(error) { return }
            if !Task.isCancelled {
                statusText = "二次验证失败："
                    + error.localizedDescription
            }
        }
    }

    /// 会话类 cookie 的键名口径（捞罐命中判定与
    /// 「config 里仍无会话 cookie」判定共用）。
    private static let sessionCookieNames: Set<String> = [
        "sessionid", "sessionid_ss", "sid_tt", "sid_guard",
    ]

    /// v100：捞签名器 WebView 的 cookie 罐（见
    /// signer.harvestCookies）：qishui/douyin 域全取
    /// 拼串，含会话类键任一即并进 config.cookie；命
    /// 中键名记进探针（无命中记空表，供判读区分「罐
    /// 里根本没有」与「没捞」）。v106：合并改新会话
    /// 优先（见函数内注），探针同段加记跳过数「跳N」。
    /// v107：加轮次参数（默认 1，探针输出不变）；
    /// redirect 补捞后的第二轮以 round: 2 记「捞罐2」。
    private func harvestSignerCookies(round: Int = 1) async {
        let cookies = await signer.harvestCookies()
        let matched = cookies.filter {
            $0.domain.contains("qishui.com")
                || $0.domain.contains("douyin.com")
        }
        let hits = matched.map(\.name).filter {
            Self.sessionCookieNames.contains($0)
        }
        // v106：新会话优先——拼串前先 parse 现有
        // config：会话类四名里 config 已有非空值者，
        // 仓值跳过不拼（防仓里旧 sessionid 拼在 poll
        // 刚并入的新 session_cookie 之后、经 parse
        // 后写覆盖把新会话盖掉）；非会话类照旧全拼。
        let existing =
            QishuiAuthV6Runtime.shared.getConfig().cookie
        let existingDict =
            QishuiAuthV6.parseCookieString(existing)
        var skipped = 0
        var parts: [String] = []
        for cookie in matched {
            if Self.sessionCookieNames.contains(cookie.name),
               !(existingDict[cookie.name] ?? "").isEmpty {
                skipped += 1
                continue
            }
            parts.append("\(cookie.name)=\(cookie.value)")
        }
        let probeName = round > 1 ? "捞罐\(round)" : "捞罐"
        QishuiAuthV6.appendPollProbe(
            "\(probeName)[\(hits.joined(separator: ","))]跳\(skipped)")
        syncPollProbe()
        guard !hits.isEmpty, !parts.isEmpty else { return }
        let harvested = parts.joined(separator: "; ")
        let merged = existing
            + (existing.isEmpty ? "" : "; ")
            + harvested
        QishuiAuthV6Runtime.shared.updateConfig {
            $0.cookie = merged
        }
    }

    /// config.cookie 里是否已有会话类 cookie
    /// （整串拆字典判四键任一非空）。
    private func configHasSessionCookie() -> Bool {
        let dict = QishuiAuthV6.parseCookieString(
            QishuiAuthV6Runtime.shared.getConfig().cookie)
        return Self.sessionCookieNames.contains {
            !(dict[$0] ?? "").isEmpty
        }
    }

    /// v106：把 config.cookie 里的会话四名整段剔除
    /// 后存回（其余段逐字保留、原序不变）；config
    /// 为空或剔后无变化则不写。
    private static func stripSessionCookiesFromConfig() {
        let runtime = QishuiAuthV6Runtime.shared
        let cookie = runtime.getConfig().cookie
        guard !cookie.isEmpty else { return }
        let kept = cookie.split(separator: ";")
            .map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            .filter { segment in
                let name = segment
                    .split(separator: "=", maxSplits: 1)
                    .first
                    .map {
                        $0.trimmingCharacters(
                            in: .whitespaces)
                    } ?? ""
                return !sessionCookieNames.contains(name)
            }
        let stripped = kept.joined(separator: "; ")
        if stripped != cookie {
            runtime.updateConfig { $0.cookie = stripped }
        }
    }

    /// v107：新设备身份——strip 后 config.cookie 为
    /// 空（退出/首登态）时重新生成 device_id /
    /// install_id 写回持久化，扮首次登录逼服务器在
    /// confirmed 正文恢复下发整串 session_cookie（设
    /// 备实证：已反复授权的持久 device_id 只回
    /// redirect_url + 仓内残缺子集，见 V107-NOTES）。
    /// 生成口径与 QishuiAuthV6.ensureIdentity 逐字
    /// 同：randomDigits(16, firstMax: 8) / (15, 同)。
    /// cookie 非空的复扫流程不换身份；命中记探针
    /// 「新身份1」。
    private static func rotateDeviceIdentityIfCookieEmpty() {
        let runtime = QishuiAuthV6Runtime.shared
        guard runtime.getConfig().cookie.isEmpty else { return }
        runtime.updateConfig {
            $0.deviceId = QishuiAuthV6.randomDigits(
                16, firstMax: 8)
            $0.installId = QishuiAuthV6.randomDigits(
                15, firstMax: 8)
        }
        QishuiAuthV6.appendPollProbe("新身份1")
    }

    /// v107：从 confirmed 回包原文取 data.redirect_url
    /// （非空且能成 URL 才回，其余回 nil 不补捞）。
    private static func redirectURL(fromRaw raw: String) -> URL? {
        guard let envelope = QishuiJSON.parse(Data(raw.utf8))
        else { return nil }
        let value = QishuiJSON.str(
            QishuiJSON.obj(envelope, "data"), "redirect_url")
        guard !value.isEmpty else { return nil }
        return URL(string: value)
    }

    /// v100：confirmed 的收尾——正文没带 cookie 时
    /// 两道补捞：先捞签名器 cookie 罐；仍无会话类
    /// cookie 则多轮询最多 4 发（2.5 秒一发，照单发
    /// 口径重发 check，出错即停、合并到即停）；仍无
    /// 照常走 finishLogin，但终局状态行附最后一发
    /// 回包原文截断（fallbackRaw，见 finishLogin）。
    /// v107：在多轮询兜底之前加一道 redirect 补捞
    /// （见函数内注）。
    private func confirmAndFinish(
        token: String, lastRaw: String
    ) async {
        await harvestSignerCookies()
        if configHasSessionCookie() {
            await finishLogin()
            return
        }
        // v107：redirect 补捞——confirmed 正文仍无整串
        // 且 data 带 redirect_url 时（设备实证），跟随
        // 该 URL 让 WebKit 把跳转链的 Set-Cookie 落进
        // 共享罐，再捞一轮（探针记「捞罐2」）；命中即
        // 收口，未命中才走下面的多轮询兜底。
        if let redirectURL = Self.redirectURL(fromRaw: lastRaw) {
            await signer.followRedirect(redirectURL)
            if Task.isCancelled { return }
            await harvestSignerCookies(round: 2)
            if configHasSessionCookie() {
                await finishLogin()
                return
            }
        }
        var raw = lastRaw
        for _ in 0..<4 {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if Task.isCancelled { return }
            do {
                let payload =
                    QishuiAuthV6.buildCheckQrConnectPayload(
                        token: token)
                let response = try await signer.request(payload)
                raw = response.body
                _ = try QishuiAuthV6
                    .processCheckQrConnectResponse(
                        httpStatus: response.status,
                        body: response.body)
                syncPollProbe()
            } catch {
                break
            }
            if configHasSessionCookie() {
                await finishLogin()
                return
            }
        }
        await finishLogin(fallbackRaw: raw)
    }

    /// session_cookie 已按 Min 口径并进 config.cookie；
    /// v99：落盘改走 adoptAuthV6PassportCookie 无条件
    /// 先存（/me 降为诊断，见 V99-NOTES）——v98 走
    /// acceptWebLoginCookies 的网页口径验 /me，未见档
    /// 案即整段丢弃 passport 会话，设备实证翻车。候
    /// 选拼装口径不变：整串拆字典、sessionid/
    /// sessionid_ss 以 qishui.com 域作候选。
    private func finishLogin(fallbackRaw: String? = nil) async {
        let cookie = QishuiAuthV6Runtime.shared.getConfig().cookie
        guard !cookie.isEmpty else {
            // v100：补捞仍无时附最后一发回包原文截断
            // 300 字符供截图判读（照 MFA 分支 raw
            // 留痕口径）；无原文时保持原句。
            if let fallbackRaw, !fallbackRaw.isEmpty {
                statusText = "未收到 session_cookie，请重新取码："
                    + String(fallbackRaw.prefix(300))
            } else {
                statusText = "未收到 session_cookie，请重新取码"
            }
            return
        }
        statusText = "已收到 session_cookie，正在保存…"
        let dict = QishuiAuthV6.parseCookieString(cookie)
        var candidates: [QishuiSessionCandidate] = []
        for name in ["sessionid", "sessionid_ss"] {
            if let value = dict[name], !value.isEmpty {
                candidates.append(QishuiSessionCandidate(
                    domain: "qishui.com", name: name, value: value))
            }
        }
        let nickname = await QishuiClient.shared
            .adoptAuthV6PassportCookie(
                jar: cookie, dict: dict, candidates: candidates)
        if let nickname {
            statusText = "登录成功：\(nickname)"
        } else {
            statusText = "登录成功（已保存），请下拉刷新收藏验证"
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        if !Task.isCancelled { dismiss() }
    }
}
