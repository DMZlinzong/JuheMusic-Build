import CommonCrypto
import CryptoKit
import Foundation

/// 酷狗音乐（v83，第四音源，一期；v89 二期补收藏全同步）：
/// 按移植设计 B（PORT-DESIGN-QQ-KUGOU.md）+ Mineradio
/// 2.2.0 的 kugou-api.js 逐项复现。
/// 登录 = 官网登录页收割（KugouWebLoginView 在 www.kugou.com
/// 官方页里完成登录后收割 cookie，LoginService 落盘）；本类
/// 负责 cookie 解析（extractKugouAuth）、搜索（无签名）、
/// 取址三路（H5 网关签名路 + 移动老口 + Web 口，均 Mineradio
/// 原形状）、歌词（krcs 无授权口）。
/// v89（二期）：喜欢单全套——认领喜欢单（get_all_list 三级
/// 认领）、分页拉全（get_list_all_file，addtime → 真实收藏
/// 时间）、加/删收藏（add_song / delete_songs + fileid 查找，
/// 写后复查判成败）、喜欢指纹（认领单计数）。取址第 4 路
/// 安卓网关是三期，安卓盐常量先在常量区收纳。
///
/// 偏离 Mineradio 的传输层适配（V83-NOTES 已记）：搜索与
/// 移动取址端点 Mineradio 用 http，本 App 无 ATS 例外、
/// 明文 HTTP 会被系统拦截，两端点均有 TLS 入口，改 https，
/// 参数与回包不变；取到的 http 音频地址在出口统一升 https
/// （与 SourceResponseDecoder 的 v22 口径一致）。

// MARK: - 错误

enum KugouError: LocalizedError {
    /// 未达播放级（无 token）且歌曲要求登录。
    case authRequired(String)
    /// 歌曲需要会员 / 付费权限。
    case vipRequired(String)
    /// 三路全灭且无明确受限原因（服务端未给地址）。
    case noPlayURL(String)
    case network(String)
    case invalidResponse
    /// v126：服务端明确回 token 过期（网关 status=0 +
    /// error_code=20010，无文案；安卓线活体探针实证）。
    /// 调用方据此走一次静默续期 + 原请求重试，续不上才
    /// 转 authRequired 明示重新登录，不静默装正常。
    case tokenExpired(String)

    var errorDescription: String? {
        switch self {
        case .tokenExpired(let message): return message
        case .authRequired(let message): return message
        case .vipRequired(let message): return message
        case .noPlayURL(let message): return message
        case .network(let message): return message
        case .invalidResponse: return "酷狗响应解析失败"
        }
    }
}

// MARK: - 凭证解析（extractKugouAuth 移植）

/// 酷狗凭证解析结果。mid 在此只带 cookie 里的 kg_mid 原值
/// （可为空串）——落盘 mid 的解析规则（旧会话 → kg_mid →
/// 新生成）在 LoginService；请求时的有效 mid 由
/// KugouClient.auth(for:) 补齐。
struct KugouAuth {
    var userid: String = ""
    var token: String = ""
    var mid: String = ""
    var dfid: String = "-"
    var nickname: String = ""
    var avatar: String = ""
    /// loggedIn = userid 有效（非空非 "0"）或存在 KuGoo 复合 cookie。
    var loggedIn: Bool = false
    /// playbackReady = userid 有效且 token 非空（网关类接口全部门控在这条上）。
    var playbackReady: Bool = false
    /// 原始 cookie 串（拼请求 Cookie 头用）。
    var rawCookie: String = ""
}

final class KugouClient {
    static let shared = KugouClient()

    /// 赋值同步落盘、init 读回）——认领到哪张单、写发成没
    /// 成、复查在不在，全记在这里，MusicSourceAPI 拼进
    /// 「酷狗 我喜欢」诊断行尾，设备截图可核。
    private(set) var lastCollectionProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastCollectionProbe,
                forKey: Self.lastCollectionProbeDefaultsKey)
        }
    }
    var lastUncollectProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastUncollectProbe,
                forKey: Self.lastUncollectProbeDefaultsKey)
        }
    }
    private static let lastCollectionProbeDefaultsKey =
        "juhe.kugou.lastCollectionProbe"
    private static let lastUncollectProbeDefaultsKey =
        "juhe.kugou.lastUncollectProbe"

    /// v90：最近一轮喜欢拉取的首条条目形状探针（键名 +
    /// 时间类键原值，见 likedEntryProbe）——MusicSourceAPI
    /// 拼进「酷狗 我喜欢」页脚段，定因 addtime 为何没
    /// 映射上（v89 设备时戳 0/10）。诊断专用、无行为。
    private(set) var lastLikedEntryProbe: String = ""

    /// v90：最近一次收藏写（收 / 取消）的原始回包记录
    /// ——时刻 · HTTP · 业务码 · 字节 · 原文前 200 字，
    /// 落盘粘性（同 lastCollectionProbe 口径）：写发出去
    /// 服务器到底回了什么，截图与事后都可核（探针规矩：
    /// 原话留存、失败不丢）。
    private(set) var lastWriteRawProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastWriteRawProbe,
                forKey: Self.lastWriteRawProbeDefaultsKey)
        }
    }
    private static let lastWriteRawProbeDefaultsKey =
        "juhe.kugou.lastWriteRawProbe"

    /// v126：酷狗 token 续期全链探针（kg-auth 口径，只记
    /// 事件与结果码、绝不记 token 值）：expired / refresh
    /// ok / refresh fail code=… / notoken / badresp /
    /// suppressed。落盘粘性同 lastCollectionProbe，续期
    /// 事件同时写入 lastCollectionProbe 借现有诊断行露出。
    private(set) var lastTokenRefreshProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastTokenRefreshProbe,
                forKey: Self.lastTokenRefreshProbeDefaultsKey)
        }
    }
    private static let lastTokenRefreshProbeDefaultsKey =
        "juhe.kugou.lastTokenRefreshProbe"

    /// v127：最近一次酷狗收藏拉取结果探针（粘性落盘，
    /// 设置页酷狗行下小字露出）：ok 首数/总数，或 fail
    /// 阶段与原始错误短文。只记结果与码，不记 token 值。
    /// v126 探针借首页诊断行露出，但诊断行 v114 已删
    /// 渲染、用户看不到——v127 改设置页直显。
    private(set) var lastLikedFetchProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastLikedFetchProbe,
                forKey: Self.lastLikedFetchProbeDefaultsKey)
        }
    }
    private static let lastLikedFetchProbeDefaultsKey =
        "juhe.kugou.lastLikedFetchProbe"
    /// v131：App 短信登录探针（kg-login，设置页第三行）：
    /// register_dev / sendcode / login 各程结局，只记
    /// 事件与码、手机号脱敏，绝不记 token/验证码。
    private(set) var lastLoginProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastLoginProbe,
                forKey: Self.lastLoginProbeDefaultsKey)
        }
    }
    private static let lastLoginProbeDefaultsKey =
        "juhe.kugou.lastLoginProbe"
    /// v131：续期回 20018（token 不被认）粘性标记——
    /// 设置页酷狗行显「已过期」点按直达短信登录；
    /// 登录成功/续期成功清掉。
    private(set) var kugouTokenExpiredFlag: Bool = false {
        didSet {
            UserDefaults.standard.set(
                kugouTokenExpiredFlag,
                forKey: Self.kugouTokenExpiredDefaultsKey)
        }
    }
    private static let kugouTokenExpiredDefaultsKey =
        "juhe.kugou.tokenExpiredFlag"
    /// v131：最近一次续期/短信登录成功时刻（冷启动
    /// >24h 补刷判定用，持久化跨进程）。
    private var lastRefreshSuccessAt: Date? {
        didSet {
            if let lastRefreshSuccessAt {
                UserDefaults.standard.set(
                    lastRefreshSuccessAt.timeIntervalSince1970,
                    forKey: Self.lastRefreshSuccessDefaultsKey)
            }
        }
    }
    private static let lastRefreshSuccessDefaultsKey =
        "juhe.kugou.lastRefreshSuccessAt"

    /// v126：续期防环抑制窗（安卓线 30 秒口径）——窗内
    /// 再遇过期不重复续，避免同步多槽连环打续期端点。
    private var lastRefreshAttemptAt: Date?

    /// v89（二期）：hash（小写）→ fileid 缓存——喜欢单全量
    /// 拉取与 fileid 扫描时顺手填，删收藏时优先命中（同
    /// Mineradio kugouLikeFileIdByHash）；加/删成功后按
    /// Mineradio 口径摘除该 hash（fileid 会变/失效）。
    private var fileIdByHash: [String: String] = [:]

    private init() {
        lastCollectionProbe = UserDefaults.standard.string(
            forKey: Self.lastCollectionProbeDefaultsKey) ?? ""
        lastUncollectProbe = UserDefaults.standard.string(
            forKey: Self.lastUncollectProbeDefaultsKey) ?? ""
        lastWriteRawProbe = UserDefaults.standard.string(
            forKey: Self.lastWriteRawProbeDefaultsKey) ?? ""
        lastTokenRefreshProbe = UserDefaults.standard.string(
            forKey: Self.lastTokenRefreshProbeDefaultsKey) ?? ""
        lastLikedFetchProbe = UserDefaults.standard.string(
            forKey: Self.lastLikedFetchProbeDefaultsKey) ?? ""
        lastLoginProbe = UserDefaults.standard.string(
            forKey: Self.lastLoginProbeDefaultsKey) ?? ""
        kugouTokenExpiredFlag = UserDefaults.standard.bool(
            forKey: Self.kugouTokenExpiredDefaultsKey)
        let successStamp = UserDefaults.standard.double(
            forKey: Self.lastRefreshSuccessDefaultsKey)
        lastRefreshSuccessAt = successStamp > 0
            ? Date(timeIntervalSince1970: successStamp) : nil
    }

    // MARK: - 常量区（签名细节单点收纳，盐轮换时只改这里，B.4）

    /// H5 网关签名盐（signatureH5Params 两侧包夹）。
    static let h5Salt = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt"
    /// 取址 key 公式盐：key = MD5(hash + 本盐 + appid + mid + userid)。
    static let signKeySalt = "57ae12eb6890223e355ccfcb74edf70d"
    /// 安卓网关签名盐（三期第 4 路取址用，一期先收纳占位）。
    static let androidSalt = "OIlwieks28dk2k092lksi2UIkp"
    static let webAppID = 1014
    static let androidAppID = 1005
    /// v131 platform 对齐清单（标准版，KuGouMusicApi
    /// util/config.json 原样：appid=1005、clientver=
    /// 20489；11083 只出现在 UA 串
    /// Android15-1070-11083-… 里，不是 clientver）。
    /// 登录（send_mobile_code/login_by_verifycode）、
    /// 续期（login_by_token）、register_dev 三路共用
    /// 本组；业务收藏网关走 H5 口径（webAppID 1014/
    /// h5ClientVer 20000）不变——那是另一套已实证
    /// 通路，不随登录 platform 漂移。
    static let androidClientVer = "20489"
    static let androidUA =
        "Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi"
    /// login_cellphone.js 登录请求专用 UA（原样）。
    static let loginUA = "Android16-1070-11440-130-0-LOGIN-wifi"
    static let h5SrcAppID = "2919"
    static let h5ClientVer = "20000"
    static let gatewayBase = "https://gateway.kugou.com"
    static let desktopUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) " +
        "AppleWebKit/537.36 (KHTML, like Gecko) " +
        "Chrome/120.0.0.0 Safari/537.36"
    static let h5UA = desktopUA

    /// 收割拼串优先级（Mineradio KUGOU_LOGIN_COOKIE_PRIORITY，
    /// B.1.1）：按此序在前拼 Cookie 串，其余键排序随后。
    static let cookiePriority = [
        "KuGoo", "token", "userid", "KugooID", "kugouID",
        "UserId", "kg_mid", "kg_dfid", "Kugou", "NickName",
    ]

    /// 无会话 / 会话缺 mid 时的进程级兜底 mid（只生成一次，
    /// 进程内稳定；落盘 mid 的规则在 LoginService，不走这里）。
    private static let fallbackMid: String = KugouClient.md5Hex(
        UUID().uuidString)

    // MARK: - MD5 / 签名

    /// MD5 十六进制（CryptoKit Insecure.MD5，iOS 13+ 系统库）。
    static func md5Hex(_ string: String) -> String {
        guard let data = string.data(using: .utf8) else { return "" }
        return Insecure.MD5.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// H5 签名：MD5(H5盐 + 排序后 k=v 无分隔拼接 [+ JSON body 串] + H5盐)。
    static func signatureH5Params(
        _ params: [String: String], bodyJSON: String?
    ) -> String {
        var text = params.keys.sorted()
            .map { "\($0)=\(params[$0] ?? "")" }
            .joined()
        if let bodyJSON { text += bodyJSON }
        return md5Hex(Self.h5Salt + text + Self.h5Salt)
    }

    /// 取址 key：MD5(hash + signKeySalt + appid + mid + userid)。
    static func signKey(
        hash: String, mid: String, userid: String, appid: Int
    ) -> String {
        md5Hex(hash + Self.signKeySalt + String(appid) + mid + userid)
    }

    /// H5 公共参数（buildKugouH5Params 移植）：clienttime 与
    /// uuid 同取当前毫秒；userid 无登录给 "0"。
    static func buildH5Params(
        auth: KugouAuth, extra: [String: String]
    ) -> [String: String] {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var params: [String: String] = [
            "srcappid": Self.h5SrcAppID,
            "clientver": Self.h5ClientVer,
            "clienttime": String(nowMs),
            "mid": auth.mid,
            "uuid": String(nowMs),
            "dfid": auth.dfid,
            "appid": String(Self.webAppID),
            "token": auth.token,
            "userid": auth.userid.isEmpty ? "0" : auth.userid,
        ]
        for (key, value) in extra { params[key] = value }
        return params
    }

    // MARK: - Cookie 解析（逐项移植 parseCookieString / parseKuGooCompound）

    /// 拆 "k=v; k=v" 串：按 ";" 切、首个 "=" 分键值、两端去空白。
    static func parseCookieString(_ cookie: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            guard let idx = part.firstIndex(of: "=") else { continue }
            let key = part[..<idx].trimmingCharacters(in: .whitespaces)
            let value = part[part.index(after: idx)...]
                .trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    /// 拆 KuGoo 复合 cookie：值是 URL 编码的 "k=v&k=v" 串，
    /// 先 percent-decode 再按 "&" 拆（解码失败按原文拆）。
    static func parseKuGooCompound(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return out }
        let text = trimmed.removingPercentEncoding ?? trimmed
        for part in text.split(separator: "&") {
            guard let idx = part.firstIndex(of: "=") else { continue }
            let key = part[..<idx].trimmingCharacters(in: .whitespaces)
            let value = part[part.index(after: idx)...]
                .trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    /// extractKugouAuth 逐项移植（B.1.1）：userid 取顶层
    /// userid|UserId|KugooID|kugouID 或复合内 KugooID|
    /// kugouID|userid|uid，去非数字；token 取顶层
    /// token|Token|t|T 或复合内 t|token；mid 只带 kg_mid
    /// 原值（可空，落盘/有效值解析在调用方）；dfid 无则 "-"；
    /// 昵称/头像自复合 cookie（NickName/Pic）解码读。
    static func extractAuth(cookieHeader: String) -> KugouAuth {
        let obj = parseCookieString(cookieHeader)
        let kugoo = parseKuGooCompound(
            obj["KuGoo"] ?? obj["kugou"] ?? obj["Kugou"] ?? "")
        func first(_ dict: [String: String], _ keys: [String]) -> String {
            for key in keys {
                if let value = dict[key], !value.isEmpty { return value }
            }
            return ""
        }
        var auth = KugouAuth()
        let topUserid = first(obj, ["userid", "UserId", "KugooID", "kugouID"])
        let rawUserid = topUserid.isEmpty
            ? first(kugoo, ["KugooID", "kugouID", "userid", "uid"])
            : topUserid
        auth.userid = rawUserid.filter { $0 >= "0" && $0 <= "9" }
        // v128：token 键名加宽（kg_token/KugooToken 与复合
        // 内 Token/T）并 percent-decode——旧口径只认
        // token|Token|t|T + 复合 t|token，键名对不上时
        // token 读成空、playbackReady 假、同步被包装层
        // 守卫静默挡下（见 V128-NOTES 根因）。
        let topToken = first(obj, [
            "token", "Token", "t", "T", "kg_token", "KugooToken",
        ])
        let rawToken = topToken.isEmpty
            ? first(kugoo, ["t", "token", "Token", "T"]) : topToken
        auth.token = rawToken.removingPercentEncoding ?? rawToken
        auth.mid = first(obj, ["kg_mid", "KG_MID", "mid"])
        let dfid = first(obj, ["kg_dfid", "KG_DFID", "dfid", "DFID"])
        auth.dfid = dfid.isEmpty ? "-" : dfid
        let compoundNick = first(kugoo, ["NickName", "nickname"])
        auth.nickname = decodeDisplayText(
            compoundNick.isEmpty
                ? first(obj, ["NickName", "nickname", "UserName", "username"])
                : compoundNick)
        let compoundPic = first(kugoo, ["Pic", "pic"])
        auth.avatar = compoundPic.isEmpty
            ? first(obj, ["Pic", "avatar"]) : compoundPic
        let hasUserid = !auth.userid.isEmpty && auth.userid != "0"
        auth.loggedIn = hasUserid
            || obj["KuGoo"] != nil || obj["kugou"] != nil
            || obj["Kugou"] != nil
        auth.playbackReady = hasUserid && !auth.token.isEmpty
        auth.rawCookie = cookieHeader
        return auth
    }

    /// 会话 → 有效凭证：解析 credential 后以直存字段覆盖
    /// （token 只认 session.kugouToken 直存、mid 只认
    /// session.kugouMid 直存——同 qqMusicKey 教训，不靠反解；
    /// 直存为空才退回 cookie 反解值）。mid 仍空时用进程级
    /// 兜底（不落盘，仅本程请求用）。
    static func auth(for session: MusicSession?) -> KugouAuth {
        guard let session else {
            var guest = KugouAuth()
            guest.mid = Self.fallbackMid
            return guest
        }
        var auth = extractAuth(cookieHeader: session.credential ?? "")
        // v128：userid 兜底认 session.accountID（登录收割
        // 落盘时 accountID = auth.userid，见 LoginService
        // kugouAcceptWebLoginCookies）。credential 反解
        // userid 失败而 accountID 在册时，旧口径 userid
        // 为空 → playbackReady 假 → 同步静默 0 首。
        // 真值表：反解 userid 有效 → 用反解值；反解空/0
        // 且 accountID 纯数字非 0 → 用 accountID；两者
        // 都无效 → userid 保持空（探针记形状定音）。
        if auth.userid.isEmpty || auth.userid == "0" {
            let accountDigits = session.accountID.filter {
                $0 >= "0" && $0 <= "9"
            }
            if accountDigits == session.accountID,
               !accountDigits.isEmpty, accountDigits != "0" {
                auth.userid = accountDigits
            }
        }
        if let token = session.kugouToken, !token.isEmpty {
            auth.token = token
        }
        if let mid = session.kugouMid, !mid.isEmpty {
            auth.mid = mid
        }
        if let dfid = session.kugouDfid, !dfid.isEmpty {
            auth.dfid = dfid
        }
        if auth.mid.isEmpty { auth.mid = Self.fallbackMid }
        let hasUserid = !auth.userid.isEmpty && auth.userid != "0"
        auth.loggedIn = hasUserid || auth.loggedIn
        auth.playbackReady = hasUserid && !auth.token.isEmpty
        return auth
    }

    // MARK: - token 静默续期（v126，login_by_token）

    /// 续期守卫真值表（先表后码，防安卓 v18.40 守卫/判空
    /// 写反重蹈）：
    /// | token | userid | 距上次续期 | 期望 |
    /// | 空 | 任意 | 任意 | 不续（notoken） |
    /// | 非空 | 空或"0" | 任意 | 不续（notoken） |
    /// | 非空 | 有效 | <30 秒 | 不续（suppressed 防环） |
    /// | 非空 | 有效 | 无记录或 ≥30 秒 | 续一次 |
    /// 续期回包：status=1 且新 token 非空 → 落盘 + 重试；
    /// status=1 但新 token 空 → badresp 不重试；
    /// status≠1 → fail code=<error_code> 不重试。
    /// v127：探针改事件链（旧事件不被新事件顶掉）：设置
    /// 页一行截图要能分清「没触发 / 触发被拒 / 续上但
    /// 重试仍失败」三支，单事件覆盖看不出顺序。链长
    /// 超 320 字从头丢最旧段。
    /// v129：探针去重真值表（先表后码）：v128 真机
    /// 同一次同步 gateway fail 同事件连记 4 段，320 字
    /// 事件链被刷屏、关键事件（refresh 结局）会被顶掉。
    /// | 链尾事件 | 距链尾时刻 | 期望 |
    /// | 与新事件全文相同 | ≤120 秒 | 不追加，链尾改
    ///   最新时刻并带 ×N 计数（N 递增） |
    /// | 与新事件全文相同 | >120 秒 | 正常追加新段 |
    /// | 与新事件不同 | 任意 | 正常追加新段 |
    /// | 链为空 | — | 首段 |
    /// 去重后仍守 320 字上限、超长丢最旧段。
    private func noteRefreshProbe(_ event: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        let timeText = formatter.string(from: Date())
        let segment = "kg-auth \(timeText) \(event)"
        func secondsOfDay(_ text: String) -> Int? {
            let parts = text.split(separator: ":")
            guard parts.count == 3,
                  let hour = Int(parts[0]),
                  let minute = Int(parts[1]),
                  let second = Int(parts[2])
            else { return nil }
            return hour * 3600 + minute * 60 + second
        }
        var chain: String?
        if !lastTokenRefreshProbe.isEmpty {
            var segments = lastTokenRefreshProbe
                .components(separatedBy: " → ")
            if let last = segments.last,
               last.hasPrefix("kg-auth ") {
                let rest = String(last.dropFirst(8))
                if rest.count > 9 {
                    let lastTime = String(rest.prefix(8))
                    var lastEvent = String(rest.dropFirst(9))
                    var count = 1
                    if let mark = lastEvent.range(
                        of: " ×", options: .backwards),
                       let parsed = Int(
                           lastEvent[mark.upperBound...]),
                       parsed > 1 {
                        count = parsed
                        lastEvent = String(
                            lastEvent[..<mark.lowerBound])
                    }
                    if lastEvent == event,
                       let before = secondsOfDay(lastTime),
                       let now = secondsOfDay(timeText) {
                        var diff = now - before
                        if diff < 0 { diff += 86400 }
                        if diff <= 120 {
                            segments[segments.count - 1] =
                                "kg-auth \(timeText) \(event)"
                                + " ×\(count + 1)"
                            chain = segments.joined(
                                separator: " → ")
                        }
                    }
                }
            }
        }
        var merged = chain ?? (lastTokenRefreshProbe.isEmpty
            ? segment
            : lastTokenRefreshProbe + " → " + segment)
        // v130：链长放宽 320→480，且裁剪时结果事件优先
        // 保留——v129 真机 refresh 结果被 suppressed/
        // gateway 重复段顶出链外，截图看不到成败。
        // 真值表：超长时先丢最旧的非结果段（suppressed/
        // gateway fail/expired/skip）；全是结果段才丢最旧
        // 结果段；链尾最新段永不丢。
        func isResultSegment(_ text: String) -> Bool {
            text.contains("refresh ok")
                || text.contains("refresh fail")
                || text.contains("refresh error")
                || text.contains("refresh gw-https")
                || text.contains("refresh login-http")
        }
        while merged.count > 480 {
            var segments = merged
                .components(separatedBy: " → ")
            guard segments.count > 1 else { break }
            if let drop = segments.dropLast().firstIndex(
                where: { !isResultSegment($0) }) {
                segments.remove(at: drop)
            } else {
                segments.removeFirst()
            }
            merged = segments.joined(separator: " → ")
        }
        lastTokenRefreshProbe = merged
        lastCollectionProbe = merged
    }

    private func noteLikedFetchProbe(_ event: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        lastLikedFetchProbe =
            "kg-liked \(formatter.string(from: Date())) \(event)"
    }

    /// v128：凭证形状探针——只记有无与长度档位
    /// （0 / s=1-15 / m=16-63 / l=64+），绝不记值。
    /// uid=有效 userid 解析结果，tok=有效 token，
    /// cred=credential 串，direct=kugouToken 直存，
    /// acct=session.accountID。设置页截图据此分清
    /// 半登录无 token / 反解失败 / 直存丢失三支。
    static func authShape(session: MusicSession?) -> String {
        func tier(_ value: String?) -> String {
            let count = value?.count ?? 0
            switch count {
            case 0: return "0"
            case 1...15: return "s"
            case 16...63: return "m"
            default: return "l"
            }
        }
        guard let session else { return "nosession" }
        let auth = auth(for: session)
        return "uid=\(tier(auth.userid))"
            + " tok=\(tier(auth.token))"
            + " cred=\(tier(session.credential))"
            + " direct=\(tier(session.kugouToken))"
            + " acct=\(tier(session.accountID))"
            + " ready=\(auth.playbackReady ? 1 : 0)"
    }

    /// v128：同步路径酷狗槽跳过/入口探针（包装层
    /// MusicSourceAPI.kugouLikedSongs 与槽位组装调用）。
    /// v127 探针只写在 likedSongs 内部，包装层守卫
    /// （playbackReady 假）提前返回时一次都走不到，
    /// 同步跑完两行仍「暂无记录」（2026-12-14 录屏
    /// 实证）。本函数保证只要同步跑过、设置页两行
    /// 必有内容：kg-liked 记本程结局，kg-auth 事件链
    /// 记跳过原因。
    func noteSyncSlotProbe(_ event: String) {
        noteLikedFetchProbe(event)
        noteRefreshProbe(event)
    }

    /// v127 鉴权类失败判定真值表（先表后码）：网关
    /// status=0 时，原始 code 与文案先记探针，再按表
    /// 决定是否抛 tokenExpired 触发续期+重试一次。
    /// | code | 文案 | 期望 |
    /// | 20010（死 token，安卓实证） | 任意 | 鉴权类，续期 |
    /// | 20017（token 失效，v128 真机实证回此码；
    ///   公开口径同义，见 V129-NOTES） | 任意 | 鉴权类，续期 |
    /// | 20018（token 失效，公开口径与 20017 同一件事
    ///   不同端点表现） | 任意 | 鉴权类，续期 |
    /// | 20028（需验证/dfid 过期，公开实证） | 任意 | 鉴权类，续期 |
    /// | 其他/无 | 含登录/token/过期/失效/鉴权/授权/验证 | 鉴权类，续期 |
    /// | 其他/无 | 含会员/付费/vip 且无上行词 | 非鉴权，不续 |
    /// | 其他/无 | 其他或空 | 非鉴权，不续，原错上抛 |
    /// 码判定在文案判定之前：鉴权码 + 会员文案仍按
    /// 鉴权类续期一次（续不上明示重新登录，不误报
    /// 会员）；非鉴权码 + 会员文案不被文案支误吞
    /// （会员/付费/vip 不在鉴权词表内）。
    /// 20016/20019 无公开证据，不纳入（无证据不乱加）。
    /// 续期失败时上层明示重新登录；非鉴权错误绝不被
    /// 误报成过期。网关读/写与播放取址三路共用本表
    /// （gatewayFailure 与 authFailureCode 同读此集）。
    private static let authFailureCodes: Set<Int> =
        [20010, 20017, 20018, 20028]

    private static func gatewayFailure(
        _ json: [String: Any]
    ) -> (code: Int, message: String, isAuth: Bool) {
        let data = KugouJSON.obj(json, "data")
        let code = Int([
            KugouJSON.num(json, "error_code"),
            KugouJSON.num(json, "errcode"),
            KugouJSON.num(json, "err_code"),
            KugouJSON.num(json, "code"),
            KugouJSON.num(data, "error_code"),
            KugouJSON.num(data, "errcode"),
            KugouJSON.num(data, "err_code"),
            KugouJSON.num(data, "code"),
        ].first { $0 != 0 } ?? 0)
        var message = Self.firstText(json, ["error", "msg", "message"])
        if message.isEmpty {
            message = Self.firstText(data, ["error", "msg", "message"])
        }
        if authFailureCodes.contains(code) {
            return (code, message, true)
        }
        let lower = message.lowercased()
        let authWords = ["登录", "token", "过期", "失效",
                         "鉴权", "授权", "验证"]
        if authWords.contains(where: { lower.contains($0) }) {
            return (code, message, true)
        }
        return (code, message, false)
    }

    /// AES-CBC/PKCS7（CommonCrypto）：key/iv 为 ASCII
    /// 字节串（key 32 字节 AES-256 或 16 字节
    /// AES-128——playlistAesEncrypt 口径，iv 16 字节），
    /// 密文十六进制小写进出。
    private static func aesCBC(
        _ data: Data, key: String, iv: String, encrypt: Bool
    ) -> Data? {
        let keyBytes = [UInt8](key.utf8)
        let ivBytes = [UInt8](iv.utf8)
        guard keyBytes.count == kCCKeySizeAES256
                || keyBytes.count == kCCKeySizeAES128,
              ivBytes.count == kCCBlockSizeAES128 else { return nil }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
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

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        let chars = [Character](hex)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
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

    /// RSA 裸 modPow（KuGouMusicApi cryptoRSAEncrypt 原样）：
    /// 明文左对齐零填充到 128 字节后 m^65537 mod n，
    /// 输出定长 256 位小写 hex。模数为标准版公钥
    /// （publicRasKey 的 modulus，e=65537）。
    private static let rsaModulusHex =
        "c8006ed03842d2628209bd314984ca5ed6cfe06e30c95f9d4704d9c49791d7a9"
        + "35ba950ecb0bc8ebf5f5994f0bac927a7eb151b3c1de343303fa539c83136e"
        + "ccfd7d7e511e2dbce18eaa9f784c9b50d443e75865979e0a5e216e46c68406"
        + "6a8d6b998580bbaa22d73f5790286bb14742e83244e44db6d707ffe162c5c7"
        + "002d45"

    /// v131：裸 modPow 本体（块右补零到模长）——
    /// cryptoRSAEncrypt（pk）与 rsaEncrypt2
    /// （register_dev 的 p，PKCS#1 v1.5 块）共用。
    private static func rsaModPowHex(
        _ messageInput: [UInt8]
    ) -> String? {
        guard let modulusData = dataFromHex(rsaModulusHex) else {
            return nil
        }
        let modulus = [UInt8](modulusData)
        var message = messageInput
        guard message.count <= modulus.count else { return nil }
        message += [UInt8](
            repeating: 0, count: modulus.count - message.count)
        // 大整数（大端字节序）modmul：double-and-add，
        // 不变式 result < modulus，左移/相加后至多减一次。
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
                if value < 0 { value += 256; borrow = 1 } else { borrow = 0 }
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

    /// cryptoRSAEncrypt 原样：明文左对齐零填充裸加密。
    private static func rsaRawEncryptHex(
        _ plaintext: String
    ) -> String? {
        rsaModPowHex([UInt8](plaintext.utf8))
    }

    /// v131 rsaEncrypt2 原样（util/crypto.js）：
    /// 标准 PKCS#1 v1.5（00 02 随机非零 PS 00 M）
    /// 后 modPow，输出定长小写 hex。register_dev
    /// 的 p 参数专用，与 pk 的裸加密不是一回事。
    private static func rsaPkcs1EncryptHex(
        _ plaintext: String
    ) -> String? {
        let body = [UInt8](plaintext.utf8)
        guard body.count <= 128 - 11 else { return nil }
        var block: [UInt8] = [0x00, 0x02]
        while block.count < 128 - body.count - 1 {
            var byte: UInt8 = 0
            while byte == 0 {
                byte = UInt8.random(in: 0...255)
            }
            block.append(byte)
        }
        block.append(0x00)
        block += body
        return rsaModPowHex(block)
    }

    /// 静默续期一次（login_by_token，KuGouMusicApi
    /// login_token.js + util/crypto.js + util/request.js
    /// 安卓签名原样复刻，标准版非 lite）：
    /// p3=AES 固定 key/iv 加密 {clienttime,token}；
    /// params=随机 tempKey 派生 AES 加密 {}；
    /// pk=RSA 裸加密 {clienttime_ms,key:tempKey}；
    /// 查询参数走安卓签名（androidSalt 包夹排序参数+body）。
    /// 成功：新 token 经 SessionStore 落盘（kugouToken
    /// 直存 + credential 串内 token 原位替换），回新 auth；
    /// 失败回 nil 并落探针（只记码，不记 token 值）。
    func refreshTokenOnce(
        auth: KugouAuth, session: MusicSession?,
        force: Bool = false
    ) async -> KugouAuth? {
        let hasUserid = !auth.userid.isEmpty && auth.userid != "0"
        guard !auth.token.isEmpty, hasUserid else {
            noteRefreshProbe("refresh fail notoken")
            return nil
        }
        // v131：force 只给短信登录成功后验通路用
        // （冷启动刚续失败 30 秒内登录成功，抑制窗
        // 不许把验通路吞掉）；日常路 force=false。
        if !force, let last = lastRefreshAttemptAt,
           Date().timeIntervalSince(last) < 30 {
            // v133：抑制窗误伤——刚续期成功 30 秒内
            // 收藏拉取判过期时回 nil 会让 kg-liked
            // fail refresh（21:35 实证）。窗内若上次
            // 续期成功，回当前 auth 让调用方重试拉取；
            // 上次失败才回 nil 防环。
            noteRefreshProbe("refresh suppressed")
            if let okAt = lastRefreshSuccessAt,
               Date().timeIntervalSince(okAt) < 30 {
                return auth
            }
            return nil
        }
        lastRefreshAttemptAt = Date()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let nowSec = nowMs / 1000
        let p3Plain = "{\"clienttime\":\(nowSec),"
            + "\"token\":\(Self.jsonString(auth.token))}"
        guard let p3Data = Self.aesCBC(
                Data(p3Plain.utf8),
                key: "90b8382a1bb4ccdcf063102053fd75b8",
                iv: "f063102053fd75b8", encrypt: true)
        else {
            noteRefreshProbe("refresh fail badresp")
            return nil
        }
        let tempKey = String(
            (0..<16).map { _ in
                "abcdefghijklmnopqrstuvwxyz0123456789"
                    .randomElement() ?? "a"
            })
        let derivedKey = String(Self.md5Hex(tempKey).prefix(32))
        let derivedIV = String(derivedKey.suffix(16))
        guard let paramsData = Self.aesCBC(
                Data("{}".utf8), key: derivedKey, iv: derivedIV,
                encrypt: true),
              let pk = Self.rsaRawEncryptHex(
                "{\"clienttime_ms\":\(nowMs),"
                    + "\"key\":\(Self.jsonString(tempKey))}")
        else {
            noteRefreshProbe("refresh fail badresp")
            return nil
        }
        let bodyText = Self.jsonObject([
            ("dfid", Self.jsonString(auth.dfid)),
            ("p3", Self.jsonString(Self.hexString(p3Data))),
            ("plat", "1"),
            ("t1", "0"),
            ("t2", "0"),
            ("t3", Self.jsonString("MCwwLDAsMCwwLDAsMCwwLDA=")),
            ("pk", Self.jsonString(pk)),
            ("params", Self.jsonString(Self.hexString(paramsData))),
            ("userid", String(Int64(auth.userid) ?? 0)),
            ("clienttime_ms", String(nowMs)),
        ])
        var query: [String: String] = [
            "dfid": auth.dfid,
            "mid": auth.mid,
            "uuid": "-",
            "appid": String(Self.androidAppID),
            "clientver": Self.androidClientVer,
            "clienttime": String(nowSec),
            "token": auth.token,
            "userid": auth.userid,
        ]
        let paramsString = query.keys.sorted()
            .map { "\($0)=\(query[$0] ?? "")" }
            .joined()
        query["signature"] = Self.md5Hex(
            Self.androidSalt + paramsString + bodyText + Self.androidSalt)
        var headers = Self.baseHeaders(auth: auth)
        headers["User-Agent"] = Self.androidUA
        headers["Content-Type"] = "application/json"
        headers["dfid"] = auth.dfid
        headers["mid"] = auth.mid
        headers["clienttime"] = String(nowSec)
        // v130 传输兜底链（真机+本机实测，见 V130-NOTES）：
        // login.user.kugou.com 的 443 不提供 TLS（握手被掐，
        // v129 真机「TLS错误导致安全连接失败」；本机 curl
        // https 同样空回包），该服务本是明文 HTTP（公开
        // Dart 实现 baseURL=http://login.user.kugou.com）。
        // 顺序：①https://gateway.kugou.com + x-router 头
        // （KuGouMusicApi 原版口径，TLS 正常、无需 ATS
        // 例外，本机空 POST 回 status=0/20010 与直连
        // http 一致）→ ②http://login.user.kugou.com 直连
        // （Info.plist 仅此域 ATS 例外）。签名/加密/body
        // 不变，只换传输层。
        // 兜底真值表（先表后码）：
        // | 本程结局 | 期望 |
        // | 传输错误（TLS/网络/HTTP 非 2xx/非 JSON） | 记探针，试下一程 |
        // | status=1 | 成功，停 |
        // | status≠1 带 error_code | 后端已答复（如 20018 拒），停，不换程 |
        // | 两程皆传输错误 | 回 nil，上层明示重新登录 |
        let endpoints: [(label: String, base: String,
                         router: String?)] = [
            ("gw-https", "https://gateway.kugou.com"
                + "/v5/login_by_token", "login.user.kugou.com"),
            ("login-http", "http://login.user.kugou.com"
                + "/v5/login_by_token", nil),
        ]
        var json: [String: Any]?
        var answeredCode: Int64?
        for endpoint in endpoints {
            guard let url = Self.makeURL(
                endpoint.base,
                query: query.keys.sorted()
                    .map { ($0, query[$0] ?? "") })
            else { continue }
            var attemptHeaders = headers
            if let router = endpoint.router {
                attemptHeaders["x-router"] = router
            }
            do {
                let attempt = try await requestJSONPost(
                    url: url, headers: attemptHeaders,
                    body: bodyText)
                if KugouJSON.num(attempt, "status") == 1 {
                    json = attempt
                    noteRefreshProbe(
                        "refresh ok via \(endpoint.label)")
                    break
                }
                answeredCode = KugouJSON.num(
                    attempt, "error_code")
                break
            } catch {
                noteRefreshProbe(
                    "refresh \(endpoint.label) error "
                    + Self.shortError(error))
            }
        }
        if let answeredCode {
            noteRefreshProbe("refresh fail code=\(answeredCode)")
            // v131：20018 = token 不被续期接口认（网页
            // 收割 token 真机实证），粘性标过期，设置
            // 页显「已过期」直达短信登录；其他码不标
            // （可能是临时失败，不误报过期）。
            if answeredCode == 20018 {
                kugouTokenExpiredFlag = true
            }
            return nil
        }
        guard let json else { return nil }
        let data = KugouJSON.obj(json, "data")
        var newToken = ""
        var newUserid = KugouJSON.str(data, "userid")
        let secuParams = KugouJSON.str(data, "secu_params")
        if !secuParams.isEmpty,
           let cipher = Self.dataFromHex(secuParams),
           let plain = Self.aesCBC(
               cipher, key: derivedKey, iv: derivedIV,
               encrypt: false),
           let text = String(data: plain, encoding: .utf8) {
            if let parsed = KugouJSON.parse(plain) {
                newToken = Self.firstText(parsed, ["token"])
                let parsedUserid = KugouJSON.str(parsed, "userid")
                if !parsedUserid.isEmpty { newUserid = parsedUserid }
            } else {
                newToken = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
        }
        if newToken.isEmpty {
            newToken = Self.firstText(data, ["token"])
        }
        guard !newToken.isEmpty else {
            noteRefreshProbe("refresh fail badresp")
            return nil
        }
        // 落盘：kugouToken 直存 + credential 串内 token 原位
        // 替换（安卓 kgReplaceToken 口径），userid 有新值一并换。
        if var updated = SessionStore.shared.session(for: .kugou)
            ?? session {
            updated.kugouToken = newToken
            var cookie = Self.parseCookieString(
                updated.credential ?? "")
            cookie["token"] = newToken
            if !newUserid.isEmpty, newUserid != "0" {
                cookie["userid"] = newUserid
            }
            updated.credential = Self.cookieHeader(from: cookie)
            SessionStore.shared.save(updated)
        }
        var refreshed = auth
        refreshed.token = newToken
        if !newUserid.isEmpty, newUserid != "0" {
            refreshed.userid = newUserid
        }
        refreshed.playbackReady = true
        lastRefreshSuccessAt = Date()
        kugouTokenExpiredFlag = false
        // 「refresh ok via <程>」已在兜底链成功处记过。
        return refreshed
    }

    // MARK: - App 短信登录（v131，换登陆方式）

    /// v131 背景：网页收割 token 过期后 login_by_token
    /// 回 20018 拒续（只认 app token，2026-12-14 真机
    /// 实证），用户拍板换 App 式登录。规格原样抄
    /// KuGouMusicApi（MakcRe，module/captcha_sent.js、
    /// login_cellphone.js、register_dev.js、util/
    /// helper.js、crypto.js、request.js、config.json）：
    /// 标准版 appid=1005/clientver=20489（config.json；
    /// 11083 只在 UA 串），安卓签名盐
    /// OIlwieks28dk2k092lksi2UIkp（androidSalt 已有），
    /// t1=0/t2=0/t3="MCwwLDAsMCwwLDAsMCwwLDA="（标准版），
    /// signParamsKey=MD5(appid+盐+clientver+data)，
    /// AES 临时 key 派生同续期（md5(tempKey) 前 32/
    /// 后 16），pk=RSA 裸加密大写 hex，register 的
    /// p=rsaEncrypt2（PKCS#1 v1.5）。常量无一猜值。

    struct KugouAppLoginResult {
        var userid: String
        var token: String
        var nickname: String
        var dfid: String
        var mid: String
    }

    /// 短信登录失败（带服务端码，UI 按码分文案：
    /// 20015/20016/20017 等，见 QRLoginView）。
    struct KugouLoginFailure: Error {
        var code: Int64
        var message: String
    }

    /// v132：探针全出口覆盖——按钮点按本身也记
    /// （tap …），UI 层经此入口写 kg-login，与
    /// 发码/登录函数内事件同链同 key。真值表：
    /// | 场景 | 期望探针 |
    /// | 点红色已过期 | settings tap … |
    /// | 点获取验证码 | sendcode tap → start → ok/fail |
    /// | 点登录 | login tap → start → ok/fail |
    /// | 点官网备选 | web fallback tap → web login … |
    /// 任一出口无探针 = 该步没被执行，截图可定音。
    func noteLoginTap(_ event: String) {
        noteLoginProbe(event)
    }

    private func noteLoginProbe(_ event: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        let segment = "kg-login "
            + "\(formatter.string(from: Date())) \(event)"
        var merged = lastLoginProbe.isEmpty
            ? segment : lastLoginProbe + " → " + segment
        while merged.count > 480 {
            var segments = merged
                .components(separatedBy: " → ")
            guard segments.count > 1 else { break }
            segments.removeFirst()
            merged = segments.joined(separator: " → ")
        }
        lastLoginProbe = merged
    }

    // 设备身份持久化键（dfid/mid/guid 一次生成永不
    // 重掷；退出登录清会话槽也不跟着死——同 QQ
    // encryptUin 保险库口径，设备身份与账号无关）。
    private static let deviceMidKey = "juhe.kugou.deviceMid"
    private static let deviceDfidKey = "juhe.kugou.deviceDfid"
    private static let deviceGuidKey = "juhe.kugou.deviceGuid"

    /// 设备身份真值表（先表后码）：
    /// | 来源 | dfid | mid |
    /// | 会话 kugouDfid 非空非"-" | 用会话值 | 会话 kugouMid 优先 |
    /// | 会话无、持久化有 | 用持久化值 | 持久化 mid |
    /// | 都无 | register_dev 注册拿 | 新生成 MD5(UUID) 落盘 |
    /// | 注册失败 | "-"（公开实现默认）继续登录尝试 | 同上 |
    /// guid（register 指纹 imei/uuid）一次生成落盘。
    private func deviceIdentity(
        session: MusicSession?
    ) async -> (dfid: String, mid: String, guid: String) {
        let defaults = UserDefaults.standard
        var guid = defaults.string(forKey: Self.deviceGuidKey) ?? ""
        if guid.isEmpty {
            guid = UUID().uuidString
            defaults.set(guid, forKey: Self.deviceGuidKey)
        }
        var mid = session?.kugouMid ?? ""
        if mid.isEmpty {
            mid = defaults.string(forKey: Self.deviceMidKey) ?? ""
        }
        if mid.isEmpty {
            mid = Self.md5Hex(UUID().uuidString)
        }
        defaults.set(mid, forKey: Self.deviceMidKey)
        var dfid = session?.kugouDfid ?? ""
        if dfid == "-" { dfid = "" }
        if dfid.isEmpty {
            dfid = defaults.string(forKey: Self.deviceDfidKey) ?? ""
        }
        if dfid.isEmpty {
            dfid = await registerDevice(
                session: session, mid: mid, guid: guid) ?? "-"
            if dfid != "-" {
                defaults.set(dfid, forKey: Self.deviceDfidKey)
            }
        } else {
            defaults.set(dfid, forKey: Self.deviceDfidKey)
        }
        return (dfid, mid, guid)
    }

    /// 安卓签名（signatureAndroidParams 原样）：
    /// MD5(盐 + 排序 k=v 拼接 + body + 盐)。
    private static func androidSignature(
        _ params: [String: String], body: String
    ) -> String {
        let paramsString = params.keys.sorted()
            .map { "\($0)=\(params[$0] ?? "")" }
            .joined()
        return md5Hex(androidSalt + paramsString + body + androidSalt)
    }

    /// request.js 默认参数原样：dfid/mid/uuid="-"/
    /// appid/clientver/clienttime（秒）；token/userid
    /// 有才带（调用方决定，短信两路不带旧 token）。
    private static func androidDefaultParams(
        dfid: String, mid: String,
        token: String = "", userid: String = ""
    ) -> [String: String] {
        var params: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": String(androidAppID),
            "clientver": androidClientVer,
            "clienttime": String(Int64(Date().timeIntervalSince1970)),
        ]
        if !token.isEmpty { params["token"] = token }
        if !userid.isEmpty, userid != "0" {
            params["userid"] = userid
        }
        return params
    }

    /// request.js 默认头原样（kg-rc/kg-thash/kg-rec/
    /// kg-rf 内部标识头）+ UA。
    private static func androidHeaders(
        dfid: String, mid: String, userAgent: String,
        clienttime: String
    ) -> [String: String] {
        [
            "dfid": dfid,
            "mid": mid,
            "clienttime": clienttime,
            "kg-rc": "1",
            "kg-thash": "5d816a0",
            "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "User-Agent": userAgent,
        ]
    }

    /// POST 原始 body 回原始 Data（register_dev 回包
    /// 是 base64 密文文本，不是 JSON）。
    private func requestRawPost(
        url: URL, headers: [String: String], body: String
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.httpMethod = "POST"
        request.httpBody = body.data(using: .utf8)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?
                    .statusCode ?? -1
                throw KugouError.network(
                    "酷狗请求失败（HTTP \(code)）")
            }
            return data
        } catch let error as KugouError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw KugouError.network(
                "酷狗请求失败：\(error.localizedDescription)")
        }
    }

    /// dfid 注册（register_dev.js 原样，当前公开版
    /// /risk/v3/r_register_dev；调研简报写的 v2 与
    /// 现行源码不符，以源码为准）：指纹 dataMap 默认
    /// 值逐项照抄，playlistAesEncrypt（随机 6 位 key，
    /// AES-128 key=md5(key)[0:16] iv=md5(key)[16:32]，
    /// 密文 base64 作 body），p=rsaEncrypt2({aes,uid,
    /// token})，query part=1/platid=1/p + 默认参数，
    /// 安卓签名（body 串入签）。回包 base64 解密后
    /// data.dfid。失败回 nil（dfid="-" 继续，探针记码）。
    private func registerDevice(
        session: MusicSession?, mid: String, guid: String
    ) async -> String? {
        let auth = Self.auth(for: session)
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
                  ("uid", String(Int64(auth.userid) ?? 0)),
                  ("token", Self.jsonString(auth.token)),
              ])) else {
            noteLoginProbe("register_dev fail badresp")
            return nil
        }
        let bodyText = cipher.base64EncodedString()
        var query = Self.androidDefaultParams(
            dfid: "-", mid: mid,
            token: auth.token, userid: auth.userid)
        query["part"] = "1"
        query["platid"] = "1"
        query["p"] = p
        query["signature"] = Self.androidSignature(
            query, body: bodyText)
        guard let url = Self.makeURL(
            "https://userservice.kugou.com"
                + "/risk/v3/r_register_dev",
            query: query.keys.sorted()
                .map { ($0, query[$0] ?? "") }) else {
            noteLoginProbe("register_dev fail badresp")
            return nil
        }
        var headers = Self.androidHeaders(
            dfid: "-", mid: mid, userAgent: Self.androidUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "text/plain"
        do {
            let raw = try await requestRawPost(
                url: url, headers: headers, body: bodyText)
            let text = String(decoding: raw, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // v133：badresp 带形状（长度/首字符类/
            // 是否明文 JSON，只记形状不记内容）；
            // 明文 JSON 回包兜底直读 status/error_code。
            let shape = "len=\(text.count) head="
                + (text.first.map { String($0) } ?? "-")
            var json = KugouJSON.parse(Data(text.utf8))
            if json == nil,
               let cipherData = Data(base64Encoded: text),
               let plain = Self.aesCBC(
                   cipherData, key: encryptKey,
                   iv: encryptIV, encrypt: false) {
                json = KugouJSON.parse(plain)
            }
            guard let json else {
                noteLoginProbe(
                    "register_dev fail badresp \(shape)")
                return nil
            }
            let dfid = Self.firstText(
                KugouJSON.obj(json, "data"), ["dfid"])
            if KugouJSON.num(json, "status") == 1,
               !dfid.isEmpty, dfid != "-" {
                noteLoginProbe("register_dev ok")
                return dfid
            }
            noteLoginProbe(
                "register_dev fail code="
                + "\(KugouJSON.num(json, "error_code"))")
            return nil
        } catch {
            noteLoginProbe(
                "register_dev fail " + Self.shortError(error))
            return nil
        }
    }

    /// 手机号脱敏（login_cellphone.js 原样）：
    /// 前 2 位 + "*****" + 第 11 位。
    private static func maskedMobile(_ mobile: String) -> String {
        guard mobile.count == 11 else { return "*****" }
        return String(mobile.prefix(2)) + "*****"
            + String(mobile.suffix(1))
    }

    /// 短信两路共用传输兜底（同 v130 真值表）：
    /// 传输错误试下一程；后端答复（status 任意带码）
    /// 即停。send 原版 baseURL=http://login.user
    /// .kugou.com，login 原版 https://loginservice
    /// retry.kugou.com；gateway https + x-router 已由
    /// v130 续期实证可达 login 服务，列为优先/备选
    /// 避免明文与 TLS 未知面。探针逐程记 label。
    private func loginTransportPost(
        path: String, bodyText: String,
        query: [String: String], headers: [String: String],
        endpoints: [(label: String, base: String,
                     router: String?)],
        probePrefix: String
    ) async throws -> [String: Any] {
        var lastError: Error?
        for endpoint in endpoints {
            guard let url = Self.makeURL(
                endpoint.base + path,
                query: query.keys.sorted()
                    .map { ($0, query[$0] ?? "") }) else {
                continue
            }
            var attemptHeaders = headers
            if let router = endpoint.router {
                attemptHeaders["x-router"] = router
            }
            do {
                return try await requestJSONPost(
                    url: url, headers: attemptHeaders,
                    body: bodyText)
            } catch {
                lastError = error
                noteLoginProbe(
                    "\(probePrefix) \(endpoint.label) error "
                    + Self.shortError(error))
            }
        }
        throw lastError ?? KugouError.invalidResponse
    }

    /// 发短信验证码（captcha_sent.js 原样）：
    /// body {businessid:5, mobile, plat:3}，安卓签名
    /// 默认参数。成功 status=1；失败抛带码错误，
    /// UI 按码分文案（20015 频繁/20016 上限/
    /// 20017 需验证等以服务端 error_msg 为准兜底）。
    func sendKugouMobileCode(mobile: String) async throws {
        noteLoginProbe(
            "sendcode start \(Self.maskedMobile(mobile))")
        let session = SessionStore.shared.session(for: .kugou)
        let identity = await deviceIdentity(session: session)
        let bodyText = Self.jsonObject([
            ("businessid", "5"),
            ("mobile", Self.jsonString(mobile)),
            ("plat", "3"),
        ])
        var query = Self.androidDefaultParams(
            dfid: identity.dfid, mid: identity.mid)
        query["signature"] = Self.androidSignature(
            query, body: bodyText)
        var headers = Self.androidHeaders(
            dfid: identity.dfid, mid: identity.mid,
            userAgent: Self.androidUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "application/json"
        let json = try await loginTransportPost(
            path: "/v7/send_mobile_code", bodyText: bodyText,
            query: query, headers: headers,
            endpoints: [
                ("gw-https", "https://gateway.kugou.com",
                 "login.user.kugou.com"),
                ("login-http", "http://login.user.kugou.com",
                 nil),
            ],
            probePrefix: "sendcode")
        if KugouJSON.num(json, "status") == 1 {
            noteLoginProbe(
                "sendcode ok \(Self.maskedMobile(mobile))")
            return
        }
        let code = KugouJSON.num(json, "error_code")
        noteLoginProbe("sendcode fail code=\(code)")
        throw KugouLoginFailure(
            code: code,
            message: Self.firstText(
                json, ["error_msg", "error", "msg", "message"]))
    }

    /// 短信验证码登录（login_cellphone.js 标准版原样）：
    /// params=AES({mobile,code})、pk=RSA 裸加密大写、
    /// key=signParamsKey(clienttime_ms)、t1=t2=0、
    /// t3 常量、mobile 脱敏、plat=1/support_multi=1；
    /// 头 support-calm=1 + 登录 UA。回包 secu_params
    /// 用临时 key 解密取 token/userid，或直读 data。
    func loginKugouByVerifyCode(
        mobile: String, code: String
    ) async throws -> KugouAppLoginResult {
        noteLoginProbe(
            "login start \(Self.maskedMobile(mobile))")
        let session = SessionStore.shared.session(for: .kugou)
        let identity = await deviceIdentity(session: session)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let plain = Self.jsonObject([
            ("mobile", Self.jsonString(mobile)),
            ("code", Self.jsonString(code)),
        ])
        let tempKey = String(
            (0..<16).map { _ in
                "abcdefghijklmnopqrstuvwxyz0123456789"
                    .randomElement() ?? "a"
            })
        let derivedKey = String(Self.md5Hex(tempKey).prefix(32))
        let derivedIV = String(derivedKey.suffix(16))
        guard let paramsData = Self.aesCBC(
                Data(plain.utf8),
                key: derivedKey, iv: derivedIV, encrypt: true),
              let pk = Self.rsaRawEncryptHex(Self.jsonObject([
                  ("clienttime_ms", String(nowMs)),
                  ("key", Self.jsonString(tempKey)),
              ])) else {
            noteLoginProbe("login fail badresp")
            throw KugouLoginFailure(code: 0, message: "")
        }
        // signParamsKey 原样：MD5(appid+安卓盐+clientver+data)
        let signKey = Self.md5Hex(
            String(Self.androidAppID) + Self.androidSalt
            + Self.androidClientVer + String(nowMs))
        let bodyText = Self.jsonObject([
            ("plat", "1"),
            ("support_multi", "1"),
            ("t1", "0"),
            ("t2", "0"),
            ("clienttime_ms", String(nowMs)),
            ("mobile", Self.jsonString(
                Self.maskedMobile(mobile))),
            ("key", Self.jsonString(signKey)),
            ("pk", Self.jsonString(pk.uppercased())),
            ("params", Self.jsonString(
                Self.hexString(paramsData))),
            ("t3", Self.jsonString("MCwwLDAsMCwwLDAsMCwwLDA=")),
        ])
        var query = Self.androidDefaultParams(
            dfid: identity.dfid, mid: identity.mid)
        query["signature"] = Self.androidSignature(
            query, body: bodyText)
        var headers = Self.androidHeaders(
            dfid: identity.dfid, mid: identity.mid,
            userAgent: Self.loginUA,
            clienttime: query["clienttime"] ?? "")
        headers["Content-Type"] = "application/json"
        headers["support-calm"] = "1"
        let json = try await loginTransportPost(
            path: "/v7/login_by_verifycode", bodyText: bodyText,
            query: query, headers: headers,
            endpoints: [
                ("retry-https",
                 "https://loginserviceretry.kugou.com", nil),
                ("gw-https", "https://gateway.kugou.com",
                 "login.user.kugou.com"),
                ("login-http", "http://login.user.kugou.com",
                 nil),
            ],
            probePrefix: "login")
        guard KugouJSON.num(json, "status") == 1 else {
            let failCode = KugouJSON.num(json, "error_code")
            noteLoginProbe("login fail code=\(failCode)")
            throw KugouLoginFailure(
                code: failCode,
                message: Self.firstText(
                    json, ["error_msg", "error", "msg", "message"]))
        }
        let data = KugouJSON.obj(json, "data")
        var token = ""
        var userid = KugouJSON.str(data, "userid")
        // v133：username 是 kgopen 账号名不是昵称
        // （21:35 真机实证），昵称字段优先、username
        // 只作兜底；字段键名记探针定音响应形状。
        noteLoginProbe(
            "login fields="
            + data.keys.sorted().joined(separator: ","))
        var nickname = Self.firstText(
            data, ["nickname", "nick_name", "username"])
        let secuParams = KugouJSON.str(data, "secu_params")
        if !secuParams.isEmpty,
           let cipher = Self.dataFromHex(secuParams),
           let plainData = Self.aesCBC(
               cipher, key: derivedKey, iv: derivedIV,
               encrypt: false) {
            if let parsed = KugouJSON.parse(plainData) {
                token = Self.firstText(parsed, ["token"])
                let parsedUserid = KugouJSON.str(parsed, "userid")
                if !parsedUserid.isEmpty { userid = parsedUserid }
                if nickname.isEmpty {
                    nickname = Self.firstText(
                        parsed, ["nickname", "username"])
                }
            } else if let text = String(
                data: plainData, encoding: .utf8) {
                token = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
        }
        if token.isEmpty {
            token = Self.firstText(data, ["token"])
        }
        guard !token.isEmpty, !userid.isEmpty, userid != "0" else {
            noteLoginProbe("login fail badresp")
            throw KugouLoginFailure(code: 0, message: "")
        }
        noteLoginProbe("login ok platform=std")
        lastRefreshSuccessAt = Date()
        kugouTokenExpiredFlag = false
        return KugouAppLoginResult(
            userid: userid, token: token,
            nickname: nickname,
            dfid: identity.dfid, mid: identity.mid)
    }

    /// 冷启动补刷（v131 续期节奏）：不等过期，距上次
    /// 续期/登录成功 >24h 且 token 在手时补刷一次。
    /// 真值表（先表后码）：
    /// | 会话/token | 过期标记 | 距上次成功 | 期望 |
    /// | 无/空 | 任意 | 任意 | 不刷 |
    /// | 有 | 已标 20018 | 任意 | 不刷（等短信重登） |
    /// | 有 | 未标 | 无记录或 >24h | 补刷一次 |
    /// | 有 | 未标 | ≤24h | 不刷 |
    /// 网页旧 token 无成功记录会补刷一次、回 20018
    /// 标过期——正是设置页「已过期」入口的来源。
    func refreshKugouIfStaleOnColdStart() async {
        guard let session = SessionStore.shared
                .session(for: .kugou),
              !kugouTokenExpiredFlag else { return }
        let auth = Self.auth(for: session)
        guard auth.playbackReady else { return }
        if let last = lastRefreshSuccessAt,
           Date().timeIntervalSince(last) <= 24 * 3600 {
            return
        }
        _ = await refreshTokenOnce(auth: auth, session: session)
    }


    /// 收割拼串：按优先级序在前拼（空值不收），其余键按名
    /// 排序随后（与 Mineradio 存盘串同法）。
    static func cookieHeader(from harvested: [String: String]) -> String {
        var parts: [String] = []
        var used: Set<String> = []
        for key in Self.cookiePriority {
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

    /// 请求 Cookie 头（buildKugouRequestCookie 移植）：原串
    /// 解析去重后，缺 kg_mid / kg_dfid 时用有效值补齐。
    static func buildRequestCookie(auth: KugouAuth) -> String {
        var merged = parseCookieString(auth.rawCookie)
        if merged["kg_mid"] == nil, merged["KG_MID"] == nil {
            merged["kg_mid"] = auth.mid
        }
        if merged["kg_dfid"] == nil, merged["KG_DFID"] == nil {
            merged["kg_dfid"] = auth.dfid
        }
        return merged
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    // MARK: - 显示文本解码（decodeKugouDisplayText / stripKugouHtml 移植）

    /// 显示文本解码：%uXXXX 先解；再当串里有 %XX 转义且
    /// 无中文字符时整体 percent-decode（+ 号转空格）。
    static func decodeDisplayText(_ text: String) -> String {
        var raw = text.trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { return "" }
        if raw.range(of: "%u[0-9a-fA-F]{4}",
                     options: .regularExpression) != nil {
            raw = decodePercentU(raw)
        }
        let hasCJK = raw.unicodeScalars.contains {
            (0x3400...0x9FFF).contains(Int($0.value))
        }
        if !hasCJK,
           raw.range(of: "%[0-9a-fA-F]{2}",
                     options: .regularExpression) != nil {
            let spaced = raw.replacingOccurrences(of: "+", with: " ")
            if let decoded = spaced.removingPercentEncoding {
                raw = decoded
            }
        }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    /// 去 HTML 标签后再解码（搜索回包的歌名/歌手带 <em> 等标签）。
    static func stripHtml(_ text: String) -> String {
        let untagged = text.replacingOccurrences(
            of: "<[^>]+>", with: "", options: .regularExpression)
        return decodeDisplayText(untagged)
    }

    private static func decodePercentU(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "%u([0-9a-fA-F]{4})") else { return text }
        var result = text
        let matches = regex.matches(
            in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result),
                  let hexRange = Range(match.range(at: 1), in: result),
                  let code = UInt32(result[hexRange], radix: 16),
                  let scalar = UnicodeScalar(code) else { continue }
            result.replaceSubrange(range, with: String(scalar))
        }
        return result
    }

    // MARK: - HTTP 小工具

    /// GET JSON：12 秒超时（Mineradio requestText 同量级）；
    /// 非 2xx / 网络失败 / 解析失败一律抛 KugouError。
    private func requestJSON(
        url: URL, headers: [String: String]
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        do {
            let (raw, response) = try await URLSession.shared
                .data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw KugouError.network("酷狗请求失败（HTTP \(code)）")
            }
            data = raw
        } catch let error as KugouError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw KugouError.network(
                "酷狗请求失败：\(error.localizedDescription)")
        }
        guard let json = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any] else {
            throw KugouError.invalidResponse
        }
        return json
    }

    /// v89（二期）：POST JSON 版（收藏网关专用）——与 GET 版
    /// 同口径（12 秒超时、非 2xx / 解析失败抛 KugouError）；
    /// body 是调用方拼好的有序 JSON 串，逐字节即签名串。
    /// v90：bypassCache——写后复查专用，请求头明示绕缓存
    /// （.reloadIgnoringLocalAndRemoteCacheData），不读任
    /// 何缓存副本判生死。
    private func requestJSONPost(
        url: URL, headers: [String: String], body: String,
        bypassCache: Bool = false
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.httpMethod = "POST"
        request.httpBody = body.data(using: .utf8)
        if bypassCache {
            request.cachePolicy =
                .reloadIgnoringLocalAndRemoteCacheData
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        do {
            let (raw, response) = try await URLSession.shared
                .data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw KugouError.network("酷狗请求失败（HTTP \(code)）")
            }
            data = raw
        } catch let error as KugouError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw KugouError.network(
                "酷狗请求失败：\(error.localizedDescription)")
        }
        guard let json = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any] else {
            throw KugouError.invalidResponse
        }
        return json
    }

    /// v90：POST 捕获版（收藏写路专用）——与 requestJSONPost
    /// 同口径，但把 HTTP 状态与回包原文一并带回：写请求服
    /// 务器到底回了什么必须留原话（哪怕随后按 status==0
    /// 抛错，原文已在调用方落盘）。非 2xx / 解析失败仍抛。
    private func requestJSONPostCaptured(
        url: URL, headers: [String: String], body: String
    ) async throws -> (json: [String: Any], httpStatus: Int,
                       rawBody: String) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.httpMethod = "POST"
        request.httpBody = body.data(using: .utf8)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let httpStatus: Int
        do {
            let (raw, response) = try await URLSession.shared
                .data(for: request)
            httpStatus =
                (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(httpStatus) else {
                throw KugouError.network(
                    "酷狗请求失败（HTTP \(httpStatus)）")
            }
            data = raw
        } catch let error as KugouError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw KugouError.network(
                "酷狗请求失败：\(error.localizedDescription)")
        }
        let rawBody = String(decoding: data, as: UTF8.self)
        guard let json = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any] else {
            throw KugouError.invalidResponse
        }
        return (json, httpStatus, rawBody)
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

    private static func baseHeaders(auth: KugouAuth) -> [String: String] {
        [
            "Referer": "https://www.kugou.com/",
            "User-Agent": Self.desktopUA,
            "Cookie": Self.buildRequestCookie(auth: auth),
        ]
    }

    // MARK: - 搜索（B.1.2，无签名、无需登录）

    /// song_search_v2：游客 userid 给 -1、登录给真值；
    /// 回包 data.lists[] 解析为 Song（FileHash 主键）。
    func search(
        keyword: String, session: MusicSession?
    ) async throws -> [Song] {
        try await searchPage(
            keyword: keyword, page: 1, session: session).songs
    }

    /// v113（V99-SPEC 1）：搜索全量——page 步进翻页，直到
    /// 累计达 data.total 或短页（搜索格展开拉全量用）。
    /// 按 FileHash 去重保序，页上限 50 防失控。
    func searchAll(
        keyword: String, session: MusicSession?
    ) async throws -> [Song] {
        var collected: [Song] = []
        var seen = Set<String>()
        var page = 1
        for _ in 0..<50 {
            let result: (songs: [Song], total: Int)
            do {
                result = try await searchPage(
                    keyword: keyword, page: page, session: session)
            } catch {
                // 首面失败照抛；后续页失败收口回已拉部分。
                if collected.isEmpty { throw error }
                break
            }
            for song in result.songs
            where seen.insert(song.id).inserted {
                collected.append(song)
            }
            if result.songs.count < 20
                || collected.count >= result.total { break }
            page += 1
        }
        return collected
    }

    /// 搜索单页（v113 自 search 抽出，形状逐字不变，只
    /// page 可变）；total 取 data.total（无则本页条数）。
    private func searchPage(
        keyword: String, page: Int, session: MusicSession?,
        authOverride: KugouAuth? = nil
    ) async throws -> (songs: [Song], total: Int) {
        let auth = authOverride ?? Self.auth(for: session)
        guard let url = Self.makeURL(
            "https://songsearch.kugou.com/song_search_v2",
            query: [
                ("keyword", keyword),
                ("page", String(page)),
                ("pagesize", "20"),
                ("userid", auth.userid.isEmpty ? "-1" : auth.userid),
                ("clientver", "2000"),
                ("platform", "WebFilter"),
                ("tag", "em"),
                ("filter", "2"),
                ("iscorrection", "1"),
                ("privilege_filter", "0"),
                ("filter_ver", "2"),
                ("appid", String(Self.webAppID)),
                ("token", auth.token),
                ("mid", auth.mid),
            ]) else {
            throw KugouError.invalidResponse
        }
        let json = try await requestJSON(
            url: url, headers: Self.baseHeaders(auth: auth))
        let data = json["data"] as? [String: Any]
        let lists = data?["lists"] as? [[String: Any]] ?? []
        let total = data.map { Int(KugouJSON.num($0, "total")) }
            ?? lists.count
        let songs = lists.compactMap(Self.song(fromSearchItem:))
        // v134 全路径审计：搜索是 web 口径（appid 1014）
        // 带 app token（1005）；v133 真机搜索酷狗列有
        // 结果（实证可用），但带 token 回空时游客口径
        // （userid=-1、无 token）重试一次兜底，探针记数。
        if songs.isEmpty, !auth.token.isEmpty {
            var guest = auth
            guest.token = ""
            guest.userid = ""
            guest.rawCookie = ""
            if let retry = try? await searchPage(
                keyword: keyword, page: page, session: nil,
                authOverride: guest),
               !retry.songs.isEmpty {
                noteRefreshProbe(
                    "search guest-retry count=\(retry.songs.count)")
                return retry
            }
            noteRefreshProbe("search empty code="
                + "\(Int(KugouJSON.num(json, "error_code")))")
        }
        return (songs, total > 0 ? total : lists.count)
    }

    /// mapKugouSearchItem 移植：FileHash 主键；歌手取 Singers
    /// 数组拼 " / "、退 SingerName；封面 Image 的 {size} 占位
    /// 换 240；音质链三 hash 与 album_id / album_audio_id 落
    /// Song 酷狗字段。歌名空或 hash 空的条目丢弃。
    static func song(fromSearchItem item: [String: Any]) -> Song? {
        let hash = KugouJSON.str(item, "FileHash")
        let name = stripHtml(
            firstText(item, ["SongName", "FileName", "OriSongName"]))
        guard !hash.isEmpty, !name.isEmpty else { return nil }
        var artistNames: [String] = []
        if let singers = item["Singers"] as? [[String: Any]] {
            artistNames = singers
                .map { stripHtml(firstText($0, ["name", "SingerName"])) }
                .filter { !$0.isEmpty }
        }
        let artist = artistNames.isEmpty
            ? stripHtml(KugouJSON.str(item, "SingerName"))
            : artistNames.joined(separator: " / ")
        let albumID = KugouJSON.str(item, "AlbumID")
        let mixSongID = firstText(item, ["MixSongID", "mixsongid"])
        let albumAudioRaw = firstText(
            item, ["EMixSongID", "AlbumAudioID", "album_audio_id"])
        // album_audio_id 口径（Mineradio 同）：mixsongid 是纯
        // 数字时优先它，其次 EMixSongID 等原值，再退 mixsongid。
        let mixIsNumeric = !mixSongID.isEmpty
            && mixSongID.allSatisfy { $0 >= "0" && $0 <= "9" }
        let albumAudioID = mixIsNumeric
            ? mixSongID
            : (albumAudioRaw.isEmpty ? mixSongID : albumAudioRaw)
        var cover = firstText(item, [
            "Image", "AlbumImage", "cover", "img", "album_cover",
            "album_img", "pic",
        ])
        if cover.isEmpty {
            let albumInfo = item["albuminfo"] as? [String: Any]
            cover = firstText(albumInfo, ["img", "cover", "sizable_cover"])
        }
        if cover.isEmpty {
            let transParam = item["trans_param"] as? [String: Any]
            cover = KugouJSON.str(transParam, "union_cover")
        }
        cover = cover.replacingOccurrences(of: "{size}", with: "240")
        let albumName = stripHtml(KugouJSON.str(item, "AlbumName"))
        var song = Song(
            id: hash,
            title: name,
            artist: artist,
            album: albumName.isEmpty ? nil : albumName,
            source: .kugou,
            duration: TimeInterval(KugouJSON.num(item, "Duration")),
            coverURL: Song.normalizedCoverURL(cover) // v138：酷狗 img 多为 http，升 https 防 ATS 挡
        )
        song.kugouAlbumID = albumID.isEmpty ? nil : albumID
        song.kugouAlbumAudioID = albumAudioID.isEmpty ? nil : albumAudioID
        let hq = KugouJSON.str(item, "HQFileHash")
        let sq = KugouJSON.str(item, "SQFileHash")
        let res = KugouJSON.str(item, "ResFileHash")
        song.kugouHQHash = hq.isEmpty ? nil : hq
        song.kugouSQHash = sq.isEmpty ? nil : sq
        song.kugouResHash = res.isEmpty ? nil : res
        return song
    }

    private static func firstText(
        _ dict: [String: Any]?, _ keys: [String]
    ) -> String {
        guard let dict else { return "" }
        for key in keys {
            let value = KugouJSON.str(dict, key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    // MARK: - 取址（三路串行回退，B.1.3 一期三路）

    /// 一路取址的结局：拿到地址 / 被受限（带分类与原文）/ 无结果。
    private enum PlayOutcome {
        case url(String, level: String)
        case restricted(message: String, vip: Bool, login: Bool)
        /// v127：回包带鉴权类码（码表见
        /// authFailureCodes：20010/20017/20018 死
        /// token、20028 需验证），带原始码进探针。
        case expired(code: Int)
        case miss
    }

    /// v127：回包带鉴权类码则回原始码（顶层或 data
    /// 层，error_code/errcode/err_code/code 四名都认；
    /// 码表同 gatewayFailure 真值表）。
    private static func authFailureCode(
        in json: [String: Any]
    ) -> Int? {
        let data = KugouJSON.obj(json, "data")
        return [
            KugouJSON.num(json, "error_code"),
            KugouJSON.num(json, "errcode"),
            KugouJSON.num(json, "err_code"),
            KugouJSON.num(json, "code"),
            KugouJSON.num(data, "error_code"),
            KugouJSON.num(data, "errcode"),
            KugouJSON.num(data, "err_code"),
            KugouJSON.num(data, "code"),
        ].first { authFailureCodes.contains(Int($0)) }
            .map { Int($0) }
    }

    /// 音质链候选（KUGOU_QUALITY_CHAIN 移植）：Res（Hi-Res）
    /// → SQ（无损）→ HQ（极高）→ File（标准），自请求档位起
    /// 向下、同 hash 去重。auto / dolby 自 hires 起（酷狗无
    /// 杜比档，按最高可用起链）。
    private static func hashCandidates(
        song: Song, quality: AudioQuality
    ) -> [(hash: String, level: String)] {
        let chain: [(level: String, hash: String?)] = [
            ("jymaster", song.kugouResHash),
            ("hires", song.kugouResHash),
            ("lossless", song.kugouSQHash),
            ("exhigh", song.kugouHQHash),
            ("standard", song.id),
        ]
        let startLevel: String
        switch quality {
        case .auto, .dolby: startLevel = "hires"
        case .exhigh: startLevel = "exhigh"
        case .standard: startLevel = "standard"
        }
        let start = chain.firstIndex { $0.level == startLevel } ?? 0
        var out: [(hash: String, level: String)] = []
        var seen: Set<String> = []
        for entry in chain[start...] {
            guard let hash = entry.hash, !hash.isEmpty,
                  !seen.contains(hash) else { continue }
            seen.insert(hash)
            out.append((hash, entry.level))
        }
        if out.isEmpty, !song.id.isEmpty {
            out.append((song.id, "standard"))
        }
        return out
    }

    /// H5 quality 参数（kugouQualityParam 移植）：jymaster →
    /// viper_tape、hires → hires、lossless → flac、
    /// exhigh → 320、standard → 128。
    private static func qualityParam(for level: String) -> String {
        switch level {
        case "jymaster": return "viper_tape"
        case "hires": return "hires"
        case "lossless": return "flac"
        case "exhigh": return "320"
        default: return "128"
        }
    }

    /// 取播放地址：逐候选 hash 依次试 H5 网关（要播放级）→
    /// 移动老口 → Web 口，任一拿到即回（URL 已升 https）；
    /// 全灭按最后一次受限原因抛错（会员 / 登录 / 无地址）。
    /// 无会话（游客）只走无签名两路（一期入口门放宽，
    /// V83-NOTES 已记）。
    func resolvePlayURL(
        song: Song, quality: AudioQuality, session: MusicSession?
    ) async throws -> (url: String, level: String) {
        let auth = Self.auth(for: session)
        do {
            return try await resolvePlayURLAttempt(
                song: song, quality: quality, auth: auth)
        } catch KugouError.tokenExpired {
            // v126：取址遇过期先静默续期一次，成功整路重试
            // 一次；续不上明示重新登录。游客无 token 不会
            // 进这里（attempt 只在 playbackReady 时抛过期）。
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            do {
                return try await resolvePlayURLAttempt(
                    song: song, quality: quality, auth: refreshed)
            } catch KugouError.tokenExpired {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
        }
    }

    private func resolvePlayURLAttempt(
        song: Song, quality: AudioQuality, auth: KugouAuth
    ) async throws -> (url: String, level: String) {
        let candidates = Self.hashCandidates(song: song, quality: quality)
        guard !candidates.isEmpty else {
            throw KugouError.noPlayURL("缺少酷狗歌曲 hash")
        }
        var lastRestricted: (message: String, vip: Bool, login: Bool)?
        var sawExpiredCode: Int?
        for candidate in candidates {
            if auth.playbackReady {
                let h5 = await playViaH5(
                    hash: candidate.hash, song: song,
                    auth: auth, level: candidate.level)
                switch h5 {
                case .url(let url, let level):
                    return (Self.upgradeToHTTPS(url), level)
                case .restricted(let message, let vip, let login):
                    lastRestricted = (message, vip, login)
                    // v134 真值表（播放取址安卓重试）：
                    // | H5 结局 | 安卓重试 | 期望 |
                    // | 拿到地址 | 否 | 直接播 |
                    // | 鉴权码 expired | 是，一次 | 成播/败记码 |
                    // | 登录受限（非会员） | 是，一次 | 同上 |
                    // | 会员受限 | 否 | 照旧会员提示 |
                    // | miss/无文案 | 否 | 走移动/Web 老路 |
                    // 背景：app token（1005）走 H5（1014）
                    // 被拒回过期（22:12 真机：refresh ok/
                    // kg-liked ok 同刻播放报过期），与收藏
                    // 同病；下载同走 resolvePlayURL 一并覆盖。
                    if login, !vip {
                        let android = await playViaAndroid(
                            hash: candidate.hash, song: song,
                            auth: auth, level: candidate.level)
                        switch android {
                        case .url(let url, let level):
                            return (Self.upgradeToHTTPS(url), level)
                        case .expired(let code):
                            sawExpiredCode = code
                        case .restricted(let m, let v, let l):
                            lastRestricted = (m, v, l)
                        case .miss:
                            break
                        }
                    }
                case .expired(let code):
                    sawExpiredCode = code
                    let android = await playViaAndroid(
                        hash: candidate.hash, song: song,
                        auth: auth, level: candidate.level)
                    switch android {
                    case .url(let url, let level):
                        return (Self.upgradeToHTTPS(url), level)
                    case .expired(let androidCode):
                        sawExpiredCode = androidCode
                    case .restricted(let m, let v, let l):
                        lastRestricted = (m, v, l)
                    case .miss:
                        break
                    }
                case .miss:
                    break
                }
            }
            let mobile = await playViaMobile(
                hash: candidate.hash, song: song, auth: auth)
            switch mobile {
            case .url(let url, let level):
                return (Self.upgradeToHTTPS(url), level)
            case .restricted(let message, let vip, let login):
                lastRestricted = (message, vip, login)
            case .expired(let code):
                sawExpiredCode = code
            case .miss:
                break
            }
            let web = await playViaWeb(
                hash: candidate.hash, song: song, auth: auth)
            switch web {
            case .url(let url, let level):
                return (Self.upgradeToHTTPS(url), level)
            case .restricted(let message, let vip, let login):
                lastRestricted = (message, vip, login)
            case .expired(let code):
                sawExpiredCode = code
            case .miss:
                break
            }
        }
        // v127 真值表：带 token 且（见鉴权码
        // 20010/20017/20018/20028 或登录受限文案）
        // → tokenExpired 供上层续期；
        // 游客登录受限不续、照旧 authRequired；会员受限
        // 不续、照旧 vipRequired。触发前探针记原始码。
        if auth.playbackReady, let code = sawExpiredCode {
            noteRefreshProbe("expired code=\(code) path=play")
            throw KugouError.tokenExpired(
                "酷狗登录已过期，请重新登录酷狗音乐")
        }
        if let last = lastRestricted {
            if auth.playbackReady, last.login, !last.vip {
                noteRefreshProbe("expired login-restricted path=play")
                throw KugouError.tokenExpired(
                    last.message.isEmpty
                        ? "酷狗登录已过期，请重新登录酷狗音乐"
                        : last.message)
            }
            if last.vip {
                throw KugouError.vipRequired(
                    last.message.isEmpty
                        ? "酷狗歌曲需要会员或付费权限" : last.message)
            }
            if last.login {
                throw KugouError.authRequired(
                    last.message.isEmpty
                        ? "酷狗歌曲需要登录后再播放" : last.message)
            }
            throw KugouError.noPlayURL(
                last.message.isEmpty
                    ? "酷狗未返回播放地址" : last.message)
        }
        throw KugouError.noPlayURL(
            auth.playbackReady
                ? "酷狗歌曲需要会员或付费权限"
                : "酷狗未返回播放地址，请登录后再试")
    }

    /// http → https 升级（Info.plist 无 ATS 例外，http 音频
    /// 地址 AVPlayer 播不了；酷狗 CDN 支持 https）。
    private static func upgradeToHTTPS(_ url: String) -> String {
        if url.hasPrefix("http://") {
            return "https://" + String(url.dropFirst("http://".count))
        }
        return url
    }

    /// pickKugouPlayUrl 移植：顶层与 data 内的 url / play_url /
    /// backupUrl 依次取（值可为数组，取首个非空），反转义 \/。
    private static func pickPlayUrl(_ json: [String: Any]) -> String {
        func pick(_ value: Any?) -> String {
            if let array = value as? [Any] {
                for element in array {
                    if let text = element as? String, !text.isEmpty {
                        return text
                    }
                }
                return ""
            }
            return (value as? String) ?? ""
        }
        let data = json["data"] as? [String: Any]
        for candidate in [
            pick(json["url"]), pick(json["play_url"]),
            pick(json["backupUrl"]), pick(data?["url"]),
            pick(data?["play_url"]), pick(data?["backupUrl"]),
        ] where !candidate.isEmpty {
            return candidate
                .replacingOccurrences(of: "\\/", with: "/")
                .trimmingCharacters(in: .whitespaces)
        }
        return ""
    }

    /// 受限文案判定（Mineradio 同口径）：含付费/会员/vip/
    /// 登录字样才算受限；vip 与 login 分类按命中词分。
    private static func restriction(
        _ message: String
    ) -> (vip: Bool, login: Bool)? {
        if message.isEmpty { return nil }
        let lower = message.lowercased()
        let vip = message.contains("付费") || message.contains("会员")
            || lower.contains("vip")
        let login = message.contains("登录")
        guard vip || login else { return nil }
        return (vip, login && !vip)
    }

    /// 第 1 路 H5 网关（要 playbackReady）：GET gateway
    /// /v5/url + x-router: trackercdn.kugou.com；参数 = H5
    /// 公共参数 + 取址参数，key 先入参再整体算 signature
    /// （Mineradio 序：key 在签名覆盖内）。
    private func playViaH5(
        hash: String, song: Song, auth: KugouAuth, level: String
    ) async -> PlayOutcome {
        let fileHash = hash.lowercased()
        var params = Self.buildH5Params(auth: auth, extra: [
            "album_id": song.kugouAlbumID ?? "0",
            "area_code": "1",
            "hash": fileHash,
            "ssa_flag": "is_fromtrack",
            "version": "11430",
            "quality": Self.qualityParam(for: level),
            "album_audio_id": song.kugouAlbumAudioID ?? "0",
            "behavior": "play",
            "pid": "2",
            "cmd": "26",
            "pidversion": "3001",
            "IsFreePart": "0",
            "cdnBackup": "1",
            "module": "",
        ])
        params["key"] = Self.signKey(
            hash: fileHash, mid: auth.mid, userid: auth.userid,
            appid: Self.webAppID)
        params["signature"] = Self.signatureH5Params(params, bodyJSON: nil)
        guard let url = Self.makeURL(
            Self.gatewayBase + "/v5/url",
            query: params.keys.sorted().map { ($0, params[$0] ?? "") })
        else { return .miss }
        var headers = Self.baseHeaders(auth: auth)
        headers["User-Agent"] = Self.h5UA
        headers["x-router"] = "trackercdn.kugou.com"
        guard let json = try? await requestJSON(url: url, headers: headers)
        else { return .miss }
        if let code = Self.authFailureCode(in: json) {
            return .expired(code: code)
        }
        let playURL = Self.pickPlayUrl(json)
        if KugouJSON.num(json, "status") == 1, !playURL.isEmpty {
            return .url(playURL, level: level)
        }
        let errMsg = Self.firstText(json, ["error", "msg"])
        if let kind = Self.restriction(errMsg) {
            return .restricted(
                message: errMsg, vip: kind.vip, login: kind.login)
        }
        return .miss
    }

    /// v134：安卓口径取址（KuGouMusicApi song_url.js
    /// 原样：GET /v5/url + x-router trackercdn，安卓
    /// 默认参数 appid 1005/clientver 20489 被 dataMap
    /// clientver=11430 覆盖，key=signKey(hash,mid,
    /// userid,1005)，安卓签名；page_id/ppage_id 标准版
    /// 常量）。只在 H5 鉴权失败时同路重试一次。
    private func playViaAndroid(
        hash: String, song: Song, auth: KugouAuth, level: String
    ) async -> PlayOutcome {
        let fileHash = hash.lowercased()
        var params = Self.androidDefaultParams(
            dfid: auth.dfid, mid: auth.mid,
            token: auth.token, userid: auth.userid)
        for (key, value) in [
            "album_id": song.kugouAlbumID ?? "0",
            "area_code": "1",
            "hash": fileHash,
            "ssa_flag": "is_fromtrack",
            "version": "11430",
            "page_id": "151369488",
            "quality": Self.qualityParam(for: level),
            "album_audio_id": song.kugouAlbumAudioID ?? "0",
            "behavior": "play",
            "pid": "2",
            "cmd": "26",
            "pidversion": "3001",
            "IsFreePart": "0",
            "ppage_id": "463467626,350369493,788954147",
            "cdnBackup": "1",
            "module": "",
            "clientver": "11430",
        ] { params[key] = value }
        params["key"] = Self.signKey(
            hash: fileHash, mid: auth.mid, userid: auth.userid,
            appid: Self.androidAppID)
        params["signature"] = Self.androidSignature(params, body: "")
        guard let url = Self.makeURL(
            Self.gatewayBase + "/v5/url",
            query: params.keys.sorted().map { ($0, params[$0] ?? "") })
        else { return .miss }
        var headers = Self.androidHeaders(
            dfid: auth.dfid, mid: auth.mid,
            userAgent: Self.androidUA,
            clienttime: params["clienttime"] ?? "")
        headers["x-router"] = "trackercdn.kugou.com"
        guard let json = try? await requestJSON(url: url, headers: headers)
        else {
            noteRefreshProbe("play android fail code=net")
            return .miss
        }
        if let code = Self.authFailureCode(in: json) {
            noteRefreshProbe("play android fail code=\(code)")
            return .expired(code: code)
        }
        let playURL = Self.pickPlayUrl(json)
        if KugouJSON.num(json, "status") == 1, !playURL.isEmpty {
            noteRefreshProbe("play android ok")
            return .url(playURL, level: level)
        }
        let errMsg = Self.firstText(json, ["error", "msg"])
        noteRefreshProbe(
            "play android fail code="
            + "\(Int(KugouJSON.num(json, "error_code")))")
        if let kind = Self.restriction(errMsg) {
            return .restricted(
                message: errMsg, vip: kind.vip, login: kind.login)
        }
        return .miss
    }

    /// 第 2 路移动老口（无签名）：getSongInfo.php?cmd=playInfo，
    /// key = MD5(hash + "kgcloud")；vip 登录给 1、游客 65530。
    private func playViaMobile(
        hash: String, song: Song, auth: KugouAuth
    ) async -> PlayOutcome {
        var query: [(String, String)] = [
            ("cmd", "playInfo"),
            ("hash", hash),
            ("key", Self.md5Hex(hash + "kgcloud")),
            ("album_id", song.kugouAlbumID ?? "0"),
            ("pid", "1"),
            ("forceDown", "0"),
            ("vip", auth.playbackReady ? "1" : "65530"),
        ]
        if !auth.userid.isEmpty { query.append(("userid", auth.userid)) }
        if !auth.token.isEmpty { query.append(("token", auth.token)) }
        guard let url = Self.makeURL(
            "https://m.kugou.com/app/i/getSongInfo.php", query: query)
        else { return .miss }
        var headers = Self.baseHeaders(auth: auth)
        headers["Referer"] = "https://m.kugou.com/"
        guard let json = try? await requestJSON(url: url, headers: headers)
        else { return .miss }
        if let code = Self.authFailureCode(in: json) {
            return .expired(code: code)
        }
        let playURL = Self.firstText(json, ["url", "backup_url"])
        if KugouJSON.num(json, "status") == 1, !playURL.isEmpty {
            return .url(
                playURL.trimmingCharacters(in: .whitespaces),
                level: "standard")
        }
        let errMsg = Self.firstText(json, ["error", "errmsg"])
        if let kind = Self.restriction(errMsg) {
            return .restricted(
                message: errMsg, vip: kind.vip, login: kind.login)
        }
        if !errMsg.isEmpty {
            return .restricted(message: errMsg, vip: false, login: false)
        }
        return .miss
    }

    /// 第 3 路 Web 口（无签名）：wwwapi getdata；档位由回包
    /// bitrate 反推（≥900 无损 / ≥300 极高 / 其余标准）。
    private func playViaWeb(
        hash: String, song: Song, auth: KugouAuth
    ) async -> PlayOutcome {
        var query: [(String, String)] = [
            ("r", "play/getdata"),
            ("hash", hash),
            ("album_id", song.kugouAlbumID ?? "0"),
        ]
        if let albumAudioID = song.kugouAlbumAudioID, !albumAudioID.isEmpty {
            query.append(("album_audio_id", albumAudioID))
        }
        query.append(contentsOf: [
            ("appid", String(Self.webAppID)),
            ("platid", "4"),
            ("mid", auth.mid),
            ("dfid", auth.dfid),
            ("userid", auth.userid.isEmpty ? "0" : auth.userid),
            ("token", auth.token),
        ])
        guard let url = Self.makeURL(
            "https://wwwapi.kugou.com/yy/index.php", query: query)
        else { return .miss }
        guard let json = try? await requestJSON(
            url: url, headers: Self.baseHeaders(auth: auth))
        else { return .miss }
        if let code = Self.authFailureCode(in: json) {
            return .expired(code: code)
        }
        let data = json["data"] as? [String: Any]
        let playURL = Self.firstText(data, ["play_url", "play_backup_url"])
        if KugouJSON.num(json, "status") == 1, !playURL.isEmpty {
            let bitrate = KugouJSON.num(data, "bitrate")
            let level = bitrate >= 900
                ? "lossless" : (bitrate >= 300 ? "exhigh" : "standard")
            return .url(
                playURL.replacingOccurrences(of: "\\/", with: "/")
                    .trimmingCharacters(in: .whitespaces),
                level: level)
        }
        let topErr = Self.firstText(json, ["error", "msg"])
        let errMsg = topErr.isEmpty ? KugouJSON.str(data, "msg") : topErr
        if let kind = Self.restriction(errMsg) {
            return .restricted(
                message: errMsg, vip: kind.vip, login: kind.login)
        }
        return .miss
    }

    // MARK: - 歌词（krcs，无授权，B.1.3 附带）

    /// krcs search 取 candidates[0] → download 取 base64
    /// LRC 解码直回；无候选 / 无内容回空串（调用方按空抛
    /// invalidResponse，与其他源同口径）。
    func lyrics(song: Song) async throws -> String {
        let fileHash = song.id.trimmingCharacters(in: .whitespaces)
        guard !fileHash.isEmpty else { return "" }
        var query: [(String, String)] = [
            ("ver", "1"),
            ("man", "yes"),
            ("client", "pc"),
            ("keyword", ""),
            ("duration", String(Int(song.duration))),
            ("hash", fileHash),
        ]
        if let albumAudioID = song.kugouAlbumAudioID, !albumAudioID.isEmpty {
            query.append(("album_audio_id", albumAudioID))
        }
        guard let searchURL = Self.makeURL(
            "https://krcs.kugou.com/search", query: query) else {
            return ""
        }
        let headers = [
            "Referer": "https://www.kugou.com/",
            "User-Agent": Self.desktopUA,
        ]
        let search = try await requestJSON(url: searchURL, headers: headers)
        let candidates = search["candidates"] as? [[String: Any]] ?? []
        guard let candidate = candidates.first,
              !KugouJSON.str(candidate, "id").isEmpty else {
            // v134 审计：歌词 krcs 无授权口径，不带 token，
            // 与 app token 无关；探针只记候选数定音。
            noteRefreshProbe("kg-lyrics candidates=0")
            return ""
        }
        guard let downloadURL = Self.makeURL(
            "https://krcs.kugou.com/download",
            query: [
                ("ver", "1"),
                ("client", "pc"),
                ("id", KugouJSON.str(candidate, "id")),
                ("accesskey", KugouJSON.str(candidate, "accesskey")),
                ("fmt", "lrc"),
                ("charset", "utf8"),
            ]) else {
            return ""
        }
        let lyricJSON = try await requestJSON(
            url: downloadURL, headers: headers)
        return Self.decodeLyricContent(
            KugouJSON.str(lyricJSON, "content"))
    }

    /// decodeKugouLyricContent 移植：base64 解码（去 BOM）
    /// 后含 "[" 或中文才认解码结果，否则回原文。
    static func decodeLyricContent(_ content: String) -> String {
        let raw = content.trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { return "" }
        if let data = Data(base64Encoded: raw),
           var decoded = String(data: data, encoding: .utf8) {
            if decoded.hasPrefix("\u{FEFF}") {
                decoded = String(decoded.dropFirst())
            }
            let hasCJK = decoded.unicodeScalars.contains {
                (0x4E00...0x9FA5).contains(Int($0.value))
            }
            if decoded.contains("[") || hasCJK { return decoded }
        }
        return raw
    }

    // MARK: - 收藏全同步（v89 二期，B.1.4；喜欢 = 一张特殊歌单）

    /// 认领结果：写错单是设计点名的风险，认领到的单 id /
    /// 单名 / 服务端报告总数都要能进诊断让用户核对。
    struct FavoriteListClaim {
        var listId: String
        var name: String
        /// get_all_list 里该单条目自报的歌曲数（count 系字段）。
        var total: Int
    }

    /// 有序 JSON 渲染——收藏网关的 body 串既是请求体又是
    /// 签名输入（signature 把 body 串拼在参数后），必须逐字
    /// 节一致：键序照 Mineradio 的对象字面量插入序写死，
    /// 不走字典序列化（键序不定）。
    private static func jsonEscape(_ text: String) -> String {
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

    private static func jsonString(_ text: String) -> String {
        "\"\(jsonEscape(text))\""
    }

    /// 键值对（值已是渲染好的 JSON 片段）→ JSON 对象串。
    private static func jsonObject(
        _ pairs: [(String, String)]
    ) -> String {
        "{"
            + pairs.map { "\(jsonString($0.0)):\($0.1)" }
                .joined(separator: ",")
            + "}"
    }

    /// 数字形态优先的 id 片段（Mineradio `Number(x) || x`
    /// 口径：纯数字串按数字发、否则按字符串发）。
    private static func jsonID(_ raw: String) -> String {
        Int64(raw) != nil ? raw : jsonString(raw)
    }

    /// v133：安卓口径网关请求（KuGouMusicApi 业务路
    /// 原样：默认参数 appid 1005/clientver 20489 +
    /// 安卓签名 + kg 头）。v135：router 可选——上游
    /// playlist_track_all 不带 x-router（pubsongscdn
    /// 一行被注释），v134 默认 cloudlist 路由把
    /// /pubsongs 请求错送云歌单服务，歌单详情必败；
    /// 传 nil 即不带 x-router 头，与上游逐字一致。
    /// status=0 按 gatewayFailure 真值表分流：鉴权类
    /// 抛 tokenExpired 供续期，非鉴权原码上抛——
    /// v134 一律抛 tokenExpired 会掩盖原始码、触发
    /// 无意义续期。探针记原始码。
    private func androidGatewayRequest(
        path: String, extraParams: [String: String],
        bodyText: String, auth: KugouAuth,
        router: String? = "cloudlist.service.kugou.com",
        method: String = "POST"
    ) async throws -> [String: Any] {
        var params = Self.androidDefaultParams(
            dfid: auth.dfid, mid: auth.mid,
            token: auth.token, userid: auth.userid)
        for (key, value) in extraParams { params[key] = value }
        params["signature"] = Self.androidSignature(
            params, body: bodyText)
        guard let url = Self.makeURL(
            Self.gatewayBase + path,
            query: params.keys.sorted()
                .map { ($0, params[$0] ?? "") })
        else { throw KugouError.invalidResponse }
        var headers = Self.androidHeaders(
            dfid: auth.dfid, mid: auth.mid,
            userAgent: Self.androidUA,
            clienttime: params["clienttime"] ?? "")
        if let router { headers["x-router"] = router }
        if method != "GET" {
            headers["Content-Type"] = "application/json"
        }
        let json: [String: Any]
        if method == "GET" {
            json = try await requestJSON(url: url, headers: headers)
        } else {
            json = try await requestJSONPost(
                url: url, headers: headers, body: bodyText)
        }
        if json["status"] != nil,
           KugouJSON.num(json, "status") == 0 {
            let failure = Self.gatewayFailure(json)
            noteRefreshProbe(
                "gateway android fail code=\(failure.code)"
                + " path=\(path)")
            if failure.isAuth {
                throw KugouError.tokenExpired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            throw KugouError.network(
                (failure.message.isEmpty
                    ? "酷狗网关返回失败" : failure.message)
                + (failure.code != 0
                    ? " code=\(failure.code)" : ""))
        }
        return json
    }

    /// H5 网关请求（kugouH5GatewayRequest 移植）：公共参数
    /// + 业务参数算 signature（body 串拼尾），全部参数进
    /// URL query、body 以 JSON 文本发；x-router 指
    /// cloudlist；回包 status == 0 按失败抛（带服务端原话）。
    private func h5GatewayRequest(
        path: String, extraParams: [String: String],
        bodyPairs: [(String, String)], auth: KugouAuth,
        bypassCache: Bool = false
    ) async throws -> [String: Any] {
        guard auth.playbackReady else {
            throw KugouError.authRequired("酷狗收藏同步需完整登录")
        }
        let bodyText = Self.jsonObject(bodyPairs)
        var params = Self.buildH5Params(auth: auth, extra: extraParams)
        params["signature"] = Self.signatureH5Params(
            params, bodyJSON: bodyText)
        guard let url = Self.makeURL(
            Self.gatewayBase + path,
            query: params.keys.sorted().map { ($0, params[$0] ?? "") })
        else { throw KugouError.invalidResponse }
        var headers = Self.baseHeaders(auth: auth)
        headers["User-Agent"] = Self.h5UA
        headers["x-router"] = "cloudlist.service.kugou.com"
        headers["Content-Type"] = "application/json"
        let json = try await requestJSONPost(
            url: url, headers: headers, body: bodyText,
            bypassCache: bypassCache)
        if json["status"] != nil, KugouJSON.num(json, "status") == 0 {
            // v127：每次网关失败原始 code 先记探针（真机
            // 截图定音是哪一支），鉴权类（真值表见
            // gatewayFailure）抛 tokenExpired 供上层续期
            // 重试一次；非鉴权原错上抛，不装 0 首。
            let failure = Self.gatewayFailure(json)
            let msgPart = failure.message.isEmpty
                ? "" : " msg=\(String(failure.message.prefix(40)))"
            noteRefreshProbe(
                "gateway fail code=\(failure.code) path=\(path)"
                    + " auth=\(failure.isAuth ? 1 : 0)\(msgPart)")
            if failure.isAuth {
                // v133：app token（1005）走 H5 业务网关
                // （1014）回 20017 的 platform 混用嫌疑
                // （21:35 login/refresh ok 后 kg-liked
                // fail refresh 实证）；鉴权失败先以安卓
                // 口径（1005/20489/安卓签名）同路重试
                // 一次，成则回数据，败才抛过期续期。
                if let androidJSON = try? await
                    androidGatewayRequest(
                        path: path, extraParams: extraParams,
                        bodyText: bodyText, auth: auth) {
                    noteRefreshProbe(
                        "gateway android ok path=\(path)")
                    return androidJSON
                }
                throw KugouError.tokenExpired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            // v129：非鉴权失败文案带原始码，kg-liked
            // 结局行不再只有「网关返回失败」无码可判。
            throw KugouError.network(
                (failure.message.isEmpty
                    ? "酷狗网关返回失败" : failure.message)
                    + (failure.code != 0
                        ? " code=\(failure.code)" : ""))
        }
        return json
    }

    /// v90：收藏写路网关请求（add_song / delete_songs 专
    /// 用）——与 h5GatewayRequest 逐项同形（同参数、同签
    /// 名、同头、同 status==0 判败），只多一步：拿到回包
    /// 先把 HTTP 状态与原文交 capture 落盘再判败，写失败
    /// 也不丢服务器原话。回紧凑形「写[码X 长N]」供调用方
    /// 拼进页脚探针。
    private func h5GatewayWriteRequest(
        path: String, extraParams: [String: String],
        bodyPairs: [(String, String)], auth: KugouAuth,
        isAdd: Bool
    ) async throws -> String {
        guard auth.playbackReady else {
            throw KugouError.authRequired("酷狗收藏同步需完整登录")
        }
        let bodyText = Self.jsonObject(bodyPairs)
        var params = Self.buildH5Params(auth: auth, extra: extraParams)
        params["signature"] = Self.signatureH5Params(
            params, bodyJSON: bodyText)
        guard let url = Self.makeURL(
            Self.gatewayBase + path,
            query: params.keys.sorted().map { ($0, params[$0] ?? "") })
        else { throw KugouError.invalidResponse }
        var headers = Self.baseHeaders(auth: auth)
        headers["User-Agent"] = Self.h5UA
        headers["x-router"] = "cloudlist.service.kugou.com"
        headers["Content-Type"] = "application/json"
        let (json, httpStatus, rawBody) =
            try await requestJSONPostCaptured(
                url: url, headers: headers, body: bodyText)
        let compact = noteWriteReply(
            isAdd: isAdd, httpStatus: httpStatus, rawBody: rawBody)
        if json["status"] != nil, KugouJSON.num(json, "status") == 0 {
            // v127：每次网关失败原始 code 先记探针（真机
            // 截图定音是哪一支），鉴权类（真值表见
            // gatewayFailure）抛 tokenExpired 供上层续期
            // 重试一次；非鉴权原错上抛，不装 0 首。
            let failure = Self.gatewayFailure(json)
            let msgPart = failure.message.isEmpty
                ? "" : " msg=\(String(failure.message.prefix(40)))"
            noteRefreshProbe(
                "gateway fail code=\(failure.code) path=\(path)"
                    + " auth=\(failure.isAuth ? 1 : 0)\(msgPart)")
            if failure.isAuth {
                // v134 全路径审计：收藏写入与拉取同病
                // （app token 1005 走 H5 1014 被拒），
                // 鉴权失败安卓口径同路重试一次；成回
                // 紧凑形供复查判读，败才抛过期续期。
                // 真值表同读路：鉴权码→重试，非鉴权→原错。
                if (try? await androidGatewayRequest(
                    path: path, extraParams: extraParams,
                    bodyText: bodyText, auth: auth)) != nil {
                    noteRefreshProbe(
                        "write android ok path=\(path)")
                    return compact + "安卓ok"
                }
                noteRefreshProbe(
                    "write android fail path=\(path)")
                throw KugouError.tokenExpired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            // v129：非鉴权失败文案带原始码（同读路）。
            throw KugouError.network(
                (failure.message.isEmpty
                    ? "酷狗网关返回失败" : failure.message)
                    + (failure.code != 0
                        ? " code=\(failure.code)" : ""))
        }
        return compact
    }

    /// v90：写回包落盘——全量记录（时刻 · HTTP · 业务码
    /// · 字节 · 原文前 200 字）写 lastWriteRawProbe（粘
    /// 性落盘）；回紧凑形「写[码X 长N]」进页脚。业务码
    /// 取顶层 status / error_code / err_code / code 首个
    /// 在场者，无则下钻 data 层同序。
    private func noteWriteReply(
        isAdd: Bool, httpStatus: Int, rawBody: String
    ) -> String {
        var code = "-"
        if let data = rawBody.data(using: .utf8),
           let json = KugouJSON.parse(data) {
            let codeKeys = ["status", "error_code", "err_code", "code"]
            for key in codeKeys {
                if let value = json[key] {
                    code = String("\(value)")
                    break
                }
            }
            if code == "-" {
                let inner = KugouJSON.obj(json, "data")
                for key in codeKeys {
                    if let value = inner[key] {
                        code = String("\(value)")
                        break
                    }
                }
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        lastWriteRawProbe =
            "\(isAdd ? "收" : "删")写 \(formatter.string(from: Date()))"
            + " HTTP\(httpStatus) 码\(code) 长\(rawBody.count)"
            + " \(String(rawBody.prefix(200)))"
        return "写[码\(code) 长\(rawBody.count)]"
    }

    /// extractKugouGatewayPlaylistLists 移植：data.info 是
    /// 数组直接用；否则 collect/love/self/list 四摊 + 顶层
    /// list 依次合并。
    static func extractGatewayLists(
        _ json: [String: Any]
    ) -> [[String: Any]] {
        let data = (json["data"] as? [String: Any]) ?? json
        if let info = data["info"] as? [[String: Any]] { return info }
        let info = (data["info"] as? [String: Any]) ?? data
        var out: [[String: Any]] = []
        for key in ["collect", "love", "self", "list"] {
            if let bucket = info[key] as? [[String: Any]] {
                out += bucket
            }
        }
        if let list = data["list"] as? [[String: Any]] { out += list }
        return out
    }

    /// parseKugouListId 移植：纯数字原样；collection_… 取
    /// 第 4 段（下标 3）；正则兜底同 Mineradio。
    static func parseListId(_ raw: String) -> String {
        let id = raw.trimmingCharacters(in: .whitespaces)
        if id.isEmpty { return "" }
        if id.allSatisfy({ $0 >= "0" && $0 <= "9" }) { return id }
        if id.hasPrefix("collection_") {
            let parts = id.split(separator: "_")
            if parts.count >= 5, !parts[3].isEmpty {
                return String(parts[3])
            }
        }
        if let regex = try? NSRegularExpression(
                pattern: "collection_\\d+_\\d+_(\\d+)_\\d+"),
           let match = regex.firstMatch(
                in: id, range: NSRange(id.startIndex..., in: id)),
           let range = Range(match.range(at: 1), in: id) {
            return String(id[range])
        }
        return id
    }

    /// 歌单显示名（name || listname || specialname）。
    private static func playlistDisplayName(
        _ item: [String: Any]
    ) -> String {
        firstText(item, ["name", "listname", "specialname"])
            .trimmingCharacters(in: .whitespaces)
    }

    private static func isPrimaryFavoriteName(_ name: String) -> Bool {
        name.range(
            of: "我喜欢|liked music|my favorites?",
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isFavoriteName(_ name: String) -> Bool {
        name.range(
            of: "我喜欢|我的收藏|favorite|liked",
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// pickKugouFavoritePlaylist 移植（四级）：一级名 →
    /// type==0 且一级名 → 任意收藏名 → is_default/default。
    static func pickFavoritePlaylist(
        _ lists: [[String: Any]]
    ) -> [String: Any]? {
        if let fav = lists.first(where: {
            isPrimaryFavoriteName(playlistDisplayName($0))
        }) { return fav }
        if let fav = lists.first(where: {
            KugouJSON.num($0, "type") == 0
                && isPrimaryFavoriteName(playlistDisplayName($0))
        }) { return fav }
        if let fav = lists.first(where: {
            isFavoriteName(playlistDisplayName($0))
        }) { return fav }
        if let fav = lists.first(where: {
            KugouJSON.num($0, "is_default") == 1
                || KugouJSON.num($0, "default") == 1
        }) { return fav }
        return nil
    }

    /// resolveKugouFavoriteListIdFromItem 移植。
    static func favoriteListId(from item: [String: Any]) -> String {
        let direct = firstText(
            item, ["list_create_listid", "listid", "list_id"])
        if !direct.isEmpty { return direct }
        let parsed = parseListId(
            KugouJSON.str(item, "global_collection_id"))
        if !parsed.isEmpty { return parsed }
        return KugouJSON.str(item, "id")
    }

    /// 歌单全集（get_all_list 分页合并，pagesize 50、最多
    /// 5 页兜底；Mineradio 认领只取第一页，本实现多翻几页
    /// 防歌单多的账号喜欢单不在首页——认领口径不变）。
    private func fetchAllLists(
        auth: KugouAuth
    ) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...5 {
            let json = try await h5GatewayRequest(
                path: "/v7/get_all_list",
                extraParams: ["plat": "1"],
                bodyPairs: [
                    ("userid", String(Int64(auth.userid) ?? 0)),
                    ("token", Self.jsonString(auth.token)),
                    ("total_ver", "979"),
                    ("type", "2"),
                    ("page", String(page)),
                    ("pagesize", "50"),
                ],
                auth: auth)
            let lists = Self.extractGatewayLists(json)
            all += lists
            if lists.count < 50 { break }
        }
        return all
    }

    /// 认领喜欢单：全集里按四级规则挑「我喜欢」，回带单
    /// id / 单名 / 该单自报总数；挑不到回 nil（调用方如实
    /// 报失败，不猜别的单冒充）。
    func claimFavoriteList(
        auth: KugouAuth
    ) async throws -> FavoriteListClaim? {
        let lists = try await fetchAllLists(auth: auth)
        guard let fav = Self.pickFavoritePlaylist(lists) else {
            return nil
        }
        let listId = Self.favoriteListId(from: fav)
        guard !listId.isEmpty else { return nil }
        var total = 0
        for key in ["count", "m_count", "song_count", "total",
                    "list_count"] {
            let value = Int(KugouJSON.num(fav, key))
            if value > 0 { total = value; break }
        }
        return FavoriteListClaim(
            listId: listId,
            name: Self.playlistDisplayName(fav),
            total: total)
    }

    /// 喜欢单单页（get_list_all_file）：回条目原样 + 服务端
    /// 总数（data.count，缺失回 0）。chunk 形状按 Mineradio
    /// 取 data.info || songs || lists || file（file 可为
    /// {file:[…]}）。
    private func fetchLikedPage(
        auth: KugouAuth, listId: String, page: Int,
        bypassCache: Bool = false
    ) async throws -> (items: [[String: Any]], total: Int) {
        let json = try await h5GatewayRequest(
            path: "/v4/get_list_all_file",
            extraParams: ["plat": "1"],
            bodyPairs: [
                ("listid", Self.jsonID(listId)),
                ("userid", String(Int64(auth.userid) ?? 0)),
                ("area_code", "1"),
                ("show_relate_goods", "0"),
                ("pagesize", "50"),
                ("allplatform", "1"),
                ("show_cover", "1"),
                ("type", "0"),
                ("token", Self.jsonString(auth.token)),
                ("page", String(page)),
            ],
            auth: auth, bypassCache: bypassCache)
        let data = (json["data"] as? [String: Any]) ?? [:]
        let chunk: Any? = data["info"] ?? data["songs"]
            ?? data["lists"] ?? data["file"]
        var items: [[String: Any]] = []
        if let array = chunk as? [[String: Any]] {
            items = array
        } else if let dict = chunk as? [String: Any],
                  let file = dict["file"] as? [[String: Any]] {
            items = file
        }
        return (items, Int(KugouJSON.num(data, "count")))
    }

    /// 喜欢单全量条目（服务端序旧→新，分页拉全；上限 500
    /// 页与 Mineradio 同，实际由总数/短页收口）。
    private func fetchAllLikedEntries(
        auth: KugouAuth, listId: String
    ) async throws -> (items: [[String: Any]], total: Int) {
        var all: [[String: Any]] = []
        var total = 0
        for page in 1...500 {
            let chunk = try await fetchLikedPage(
                auth: auth, listId: listId, page: page)
            if page == 1 { total = chunk.total }
            if chunk.items.isEmpty { break }
            all += chunk.items
            if chunk.items.count < 50 { break }
            if total > 0, all.count >= total { break }
        }
        return (all, total)
    }

    /// stripKugouFileName 移植：去扩展名、去「歌手 - 」前缀。
    static func stripFileName(_ raw: String, artist: String) -> String {
        var name = stripHtml(raw)
        for ext in [".mp3", ".flac", ".m4a", ".wav", ".ape", ".ogg"]
        where name.lowercased().hasSuffix(ext) {
            name = String(name.dropLast(ext.count))
            break
        }
        name = name.trimmingCharacters(in: .whitespaces)
        let artistText = stripHtml(artist)
        if !artistText.isEmpty, name.hasPrefix(artistText) {
            name = String(name.dropFirst(artistText.count))
                .trimmingCharacters(
                    in: CharacterSet(charactersIn: " \t-–—"))
        }
        return name.isEmpty ? stripHtml(raw) : name
    }

    /// mapKugouPlaylistTrack 移植：喜欢单条目 → Song。按
    /// 搜索条目的形状喂给 song(fromSearchItem:) 复用映射；
    /// fileid 顺手入缓存（删除凭证）；addtime 经
    /// Song.extractFavoriteTime 的量级窗口（秒/毫秒自动判）
    /// 归一成毫秒收藏时间——真实时间戳、原生参与合并排序，
    /// 不走位次估时。v91：addtime 若是日期时间字符串，
    /// 先经 parseKugouDateTimeMs 转 epoch 毫秒再喂判读。
    /// v92：候选键链补 "collecttime"（无下划线）——v91
    /// 设备探针实证喜欢单条目的真时间字段就是它（原值
    /// 1567426515，epoch 秒），旧链只有 collect_time /
    /// ctime 等，全落空、时戳恒 0/10。
    func songFromPlaylistItem(_ item: [String: Any]) -> Song? {
        let singers = (item["singerinfo"] as? [[String: Any]])
            ?? (item["Singers"] as? [[String: Any]]) ?? []
        let artistLabel = singers
            .map { Self.stripHtml(Self.firstText($0, ["name", "SingerName"])) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        var shaped = item
        let rawName = Self.firstText(item, ["name", "SongName", "filename"])
        shaped["SongName"] = Self.stripFileName(
            rawName, artist: artistLabel)
        shaped["FileHash"] = Self.firstText(item, ["hash", "FileHash"])
        if shaped["Singers"] == nil { shaped["Singers"] = singers }
        let albumInfo = item["albuminfo"] as? [String: Any]
        if shaped["AlbumID"] == nil {
            if let albumID = albumInfo?["id"] {
                shaped["AlbumID"] = albumID
            } else if let albumID = item["album_id"] {
                shaped["AlbumID"] = albumID
            }
        }
        if shaped["AlbumName"] == nil {
            if let albumName = albumInfo?["name"] {
                shaped["AlbumName"] = albumName
            } else if let albumName = item["album_name"] {
                shaped["AlbumName"] = albumName
            }
        }
        if shaped["MixSongID"] == nil, let mix = item["mixsongid"] {
            shaped["MixSongID"] = mix
        }
        if shaped["Duration"] == nil {
            let duration = KugouJSON.num(item, "duration")
            if duration > 0 {
                shaped["Duration"] = duration
            } else {
                let timelen = KugouJSON.num(item, "timelen")
                if timelen > 0 { shaped["Duration"] = (timelen + 500) / 1000 }
            }
        }
        if shaped["HQFileHash"] == nil {
            let hq = Self.firstText(item, ["320hash", "hqhash"])
            if !hq.isEmpty { shaped["HQFileHash"] = hq }
        }
        if shaped["SQFileHash"] == nil {
            let sq = Self.firstText(item, ["sqhash"])
            if !sq.isEmpty { shaped["SQFileHash"] = sq }
        }
        if shaped["ResFileHash"] == nil {
            let res = Self.firstText(item, ["reshash"])
            if !res.isEmpty { shaped["ResFileHash"] = res }
        }
        guard var song = Self.song(fromSearchItem: shaped) else {
            return nil
        }
        let fileId = Self.firstText(item, ["fileid", "file_id"])
        if !fileId.isEmpty {
            fileIdByHash[song.id.lowercased()] = fileId
        }
        let rawAddTime: Any? = item["addtime"] ?? item["add_time"]
            ?? item["collecttime"] ?? item["collect_time"]
            ?? item["ctime"] ?? item["belong_cd_addtime"]
        if let rawAddTime {
            // v91：字符串形态的 addtime 多半是格式化日期
            // 时间串（如 "2026-05-01 16:33:21"）而非 epoch
            // ——extractFavoriteTime 只认数值 / epoch 数字串，
            // Int64(text) 失败即丢弃（v89/v90 设备时戳
            // 0/10 的定因）。先把日期时间串转成 epoch 毫秒
            // 再喂回同一判读（合法窗口同 [2000-01-01,
            // 明天]）；数值与 epoch 串走原路不动。
            var feedValue: Any = rawAddTime
            if let text = rawAddTime as? String,
               let epochMs = Self.parseKugouDateTimeMs(text) {
                feedValue = NSNumber(value: epochMs)
            }
            let favoriteTime = Song.extractFavoriteTime(
                from: [["collect_time": feedValue]])
            if favoriteTime > 0 { song.favoriteTime = favoriteTime }
        }
        return song
    }

    /// v91：酷狗 addtime 日期时间串 → epoch 毫秒。依次
    /// 试 "yyyy-MM-dd HH:mm:ss" / ISO8601（带与不带小
    /// 数秒）/ "yyyy/MM/dd HH:mm:ss"；无时区的串按
    /// Asia/Shanghai 读（酷狗服务端时间为北京时间）；
    /// 数字串与解析不出的串回 nil（调用方走原判读）。
    private static func parseKugouDateTimeMs(
        _ text: String
    ) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, Int64(trimmed) == nil else {
            return nil
        }
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [
            .withInternetDateTime, .withFractionalSeconds,
        ]
        if let date = isoFractional.date(from: trimmed) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        if let date = isoPlain.date(from: trimmed) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        let formats = [
            "yyyy-MM-dd HH:mm:ss", "yyyy/MM/dd HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ss",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone =
                TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
        }
        return nil
    }

    /// v90：喜欢单首条条目形状探针（纯诊断）——首条顶层
    /// 键名全列 + 时间类键（键名含 time / ctime / *_at）
    /// 的原值：v89 设备时戳 0/10，addtime 到底以什么键名
    /// /形态在场，靠这一行定因（songFromPlaylistItem 的
    /// 映射口径不动）。
    private static func likedEntryProbe(
        _ item: [String: Any]?
    ) -> String {
        guard let item, !item.isEmpty else { return "首条[无]" }
        let keys = item.keys.sorted()
        var times: [String] = []
        for key in keys {
            let lowered = key.lowercased()
            guard lowered.contains("time") || lowered == "ctime"
                || lowered.hasSuffix("_at"),
                  let raw = item[key] else { continue }
            let text: String
            if let number = raw as? NSNumber {
                text = number.stringValue
            } else if let string = raw as? String {
                text = String(string.prefix(20))
            } else {
                text = String("\(raw)").prefix(20).description
            }
            times.append("\(key)=\(text)")
        }
        let timeText = times.isEmpty
            ? "无" : times.joined(separator: " ")
        return "首条[键:\(keys.joined(separator: ","))]"
            + " 时间[\(timeText)]"
    }

    // MARK: - 推荐（v134，用户「推荐里面增加酷狗的板块」）

    /// 递归找歌曲数组：响应形状未真机实证（假设边界
    /// 见 V134-NOTES），按已知键名族下钻，条目能映射
    /// 成 Song 才认；找不到回空、不造假数据。
    private func extractSongs(_ node: Any, depth: Int = 0) -> [Song] {
        guard depth < 5 else { return [] }
        if let list = node as? [[String: Any]] {
            let songs = list.compactMap { songFromPlaylistItem($0) }
            if !songs.isEmpty { return songs }
            for item in list {
                let found = extractSongs(item, depth: depth + 1)
                if !found.isEmpty { return found }
            }
            return []
        }
        if let dict = node as? [String: Any] {
            for key in ["song_list", "songlist", "songs", "list",
                        "info", "data", "items", "file",
                        "tracks", "audio_list"] {
                if let child = dict[key] {
                    let found = extractSongs(child, depth: depth + 1)
                    if !found.isEmpty { return found }
                }
            }
        }
        return []
    }

    /// 酷狗每日推荐（KuGouMusicApi everyday_recommend
    /// 原样：POST /everyday_song_recommend，安卓签名，
    /// x-router everydayrec，platform=android；app
    /// token 安卓网关口径，与 v133 收藏同路）。
    /// 过期续期一次重试（同 likedSongs 口径）。
    func dailyRecommendSongs(session: MusicSession) async throws -> [Song] {
        let auth = Self.auth(for: session)
        guard auth.playbackReady else {
            throw KugouError.authRequired("酷狗每日推荐需完整登录")
        }
        do {
            return try await dailyRecommendSongs(auth: auth)
        } catch KugouError.tokenExpired {
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            return try await dailyRecommendSongs(auth: refreshed)
        }
    }

    private func dailyRecommendSongs(auth: KugouAuth) async throws -> [Song] {
        let json = try await androidGatewayRequest(
            path: "/everyday_song_recommend",
            extraParams: ["platform": "android"],
            bodyText: "", auth: auth,
            router: "everydayrec.service.kugou.com")
        let songs = extractSongs(json)
        noteRefreshProbe("kg-daily count=\(songs.count)")
        return songs
    }

    /// 酷狗推荐歌单（KuGouMusicApi top_playlist 原样：
    /// POST /v2/special_recommend，categoryid=0 推荐，
    /// x-router specialrec；body 为 dataMap JSON，
    /// key=signParamsKey(clienttime 秒)）。
    /// 回 (id=global_collection_id/specialid, 标题, 副题)。
    func recommendedPlaylists(
        session: MusicSession
    ) async throws -> [(id: String, title: String, subtitle: String?)] {
        let auth = Self.auth(for: session)
        guard auth.playbackReady else {
            throw KugouError.authRequired("酷狗推荐歌单需完整登录")
        }
        do {
            return try await recommendedPlaylists(auth: auth)
        } catch KugouError.tokenExpired {
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            return try await recommendedPlaylists(auth: refreshed)
        }
    }

    private func recommendedPlaylists(
        auth: KugouAuth
    ) async throws -> [(id: String, title: String, subtitle: String?)] {
        let now = String(Int64(Date().timeIntervalSince1970))
        let signKey = Self.md5Hex(
            String(Self.androidAppID) + Self.androidSalt
            + Self.androidClientVer + now)
        let specialRecommend = Self.jsonObject([
            ("withtag", "1"), ("withsong", "1"), ("sort", "1"),
            ("ugc", "1"), ("is_selected", "0"),
            ("withrecommend", "1"), ("area_code", "1"),
            ("categoryid", "0"),
        ])
        let bodyText = Self.jsonObject([
            ("appid", String(Self.androidAppID)),
            ("mid", Self.jsonString(auth.mid)),
            ("clientver", Self.androidClientVer),
            ("platform", Self.jsonString("android")),
            ("clienttime", now),
            ("userid", auth.userid.isEmpty ? "0" : auth.userid),
            ("module_id", "1"), ("page", "1"), ("pagesize", "30"),
            ("key", Self.jsonString(signKey)),
            ("special_recommend", specialRecommend),
            ("req_multi", "1"), ("retrun_min", "5"),
            ("return_special_falg", "1"),
        ])
        let json = try await androidGatewayRequest(
            path: "/v2/special_recommend",
            extraParams: [:], bodyText: bodyText, auth: auth,
            router: "specialrec.service.kugou.com")
        var found: [(id: String, title: String, subtitle: String?)] = []
        func walk(_ node: Any, _ depth: Int) {
            guard depth < 5, found.count < 40 else { return }
            if let list = node as? [[String: Any]] {
                for item in list { walk(item, depth + 1) }
                return
            }
            guard let dict = node as? [String: Any] else { return }
            let id = Self.firstText(dict, [
                "global_collection_id", "specialid", "special_id",
                "id",
            ])
            let title = Self.stripHtml(Self.firstText(dict, [
                "specialname", "special_name", "name", "title",
            ]))
            if !id.isEmpty, !title.isEmpty,
               dict["hash"] == nil, dict["FileHash"] == nil,
               !found.contains(where: { $0.id == id }) {
                let count = KugouJSON.num(dict, "songcount")
                let play = KugouJSON.num(dict, "playcount")
                let subtitle = count > 0
                    ? "\(count) 首"
                    : (play > 0 ? "\(play) 次播放" : nil)
                found.append((id, title, subtitle))
            }
            for key in ["special_list", "list", "info", "data",
                        "items", "special_recommend"] {
                if let child = dict[key] { walk(child, depth + 1) }
            }
        }
        walk(json, 0)
        // v135：id 形状探针（只记形状不记值）——
        // get_other_list_file_nofilt 要 global_collection_id
        // （collection_… 形）；若推荐响应只给 numeric
        // specialid，详情程必败，靠此行定音。
        let idKind = found.first.map { entry in
            entry.id.hasPrefix("collection_")
                ? "collection"
                : (Int64(entry.id) != nil ? "numeric" : "other")
        } ?? "none"
        noteRefreshProbe(
            "kg-playlists count=\(found.count) idkind=\(idKind)")
        return found
    }

    /// 推荐歌单点开拉歌（KuGouMusicApi
    /// playlist_track_all 原样：GET
    /// /pubsongs/v2/get_other_list_file_nofilt，
    /// global_collection_id 入参，安卓签名，不带
    /// x-router；v135 兜底链见 playlistSongs(auth:)）。
    func playlistSongs(
        globalCollectionID: String, session: MusicSession
    ) async throws -> [Song] {
        let auth = Self.auth(for: session)
        guard auth.playbackReady else {
            throw KugouError.authRequired("酷狗歌单需完整登录")
        }
        do {
            return try await playlistSongs(
                globalCollectionID: globalCollectionID, auth: auth)
        } catch KugouError.tokenExpired {
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            return try await playlistSongs(
                globalCollectionID: globalCollectionID, auth: refreshed)
        }
    }

    /// v135 歌单详情兜底链真值表（23:15 真机实证
    /// v134 点开必败；根因分级见 V135-NOTES）：
    /// | 程 | 口径 | 成（count>0） | 空/败 |
    /// | 1 android | 上游原样：安卓签名、不带
    ///   x-router、pagesize=30 | 回歌 | 下一程 |
    /// | 2 android-cdn | 同 1 + x-router
    ///   pubsongscdn（上游注释行） | 回歌 | 下一程 |
    /// | 3 android-guest | 同 1 去 token/userid
    ///   （公开歌单游客可读） | 回歌 | 下一程 |
    /// | 4 h5 | H5 公共参数+H5 签名 GET +
    ///   x-router pubsongscdn | 回歌 | 抛错 |
    /// 全程败：任一程鉴权类失败抛 tokenExpired
    /// （上层续期一次整链重试），否则抛最后一程
    /// 原错；全程空回空（UI 明示拉不到）。
    /// 每程探针 kg-playlist-songs route=/count=/code=。
    private func playlistSongs(
        globalCollectionID: String, auth: KugouAuth
    ) async throws -> [Song] {
        var guest = auth
        guest.token = ""
        guest.userid = ""
        guest.playbackReady = false
        let routes: [(label: String, auth: KugouAuth,
                      router: String?, h5: Bool)] = [
            ("android", auth, nil, false),
            ("android-cdn", auth, "pubsongscdn.kugou.com", false),
            ("android-guest", guest, nil, false),
            ("h5", auth, "pubsongscdn.kugou.com", true),
        ]
        var lastError: Error?
        var sawAuthFailure = false
        for route in routes {
            do {
                let songs = try await playlistSongsAttempt(
                    globalCollectionID: globalCollectionID,
                    auth: route.auth, router: route.router,
                    h5: route.h5)
                noteRefreshProbe(
                    "kg-playlist-songs route=\(route.label)"
                    + " count=\(songs.count)")
                if !songs.isEmpty { return songs }
            } catch KugouError.tokenExpired {
                sawAuthFailure = true
                noteRefreshProbe(
                    "kg-playlist-songs route=\(route.label)"
                    + " fail auth")
            } catch {
                lastError = error
                noteRefreshProbe(
                    "kg-playlist-songs route=\(route.label)"
                    + " fail "
                    + String(error.localizedDescription
                        .prefix(40)))
            }
        }
        if sawAuthFailure {
            throw KugouError.tokenExpired(
                "酷狗登录已过期，请重新登录酷狗音乐")
        }
        if let lastError { throw lastError }
        return []
    }

    /// 单程分页拉歌：pagesize=30 与上游默认一致，
    /// 上限 40 页（1200 首）短页/无新增收口。
    private func playlistSongsAttempt(
        globalCollectionID: String, auth: KugouAuth,
        router: String?, h5: Bool
    ) async throws -> [Song] {
        var collected: [Song] = []
        var seen = Set<String>()
        for page in 1...40 {
            let extra: [String: String] = [
                "area_code": "1",
                "begin_idx": String((page - 1) * 30),
                "plat": "1", "type": "1", "mode": "1",
                "personal_switch": "1",
                "extend_fields": "abtags,hot_cmt,popularization",
                "pagesize": "30",
                "global_collection_id": globalCollectionID,
            ]
            let json: [String: Any]
            if h5 {
                json = try await h5PlaylistSongsRequest(
                    extraParams: extra, auth: auth,
                    router: router)
            } else {
                json = try await androidGatewayRequest(
                    path: "/pubsongs/v2/get_other_list_file_nofilt",
                    extraParams: extra,
                    bodyText: "", auth: auth,
                    router: router, method: "GET")
            }
            let songs = extractSongs(json)
            var added = 0
            for song in songs where seen.insert(song.id).inserted {
                collected.append(song)
                added += 1
            }
            if songs.count < 30 || added == 0 { break }
        }
        return collected
    }

    /// H5 口径歌单拉歌（兜底程）：H5 公共参数 +
    /// H5 签名 GET（同 playViaH5 构造），status=0
    /// 按 gatewayFailure 真值表分流抛错。
    private func h5PlaylistSongsRequest(
        extraParams: [String: String], auth: KugouAuth,
        router: String?
    ) async throws -> [String: Any] {
        var params = Self.buildH5Params(
            auth: auth, extra: extraParams)
        params["signature"] = Self.signatureH5Params(
            params, bodyJSON: nil)
        guard let url = Self.makeURL(
            Self.gatewayBase
                + "/pubsongs/v2/get_other_list_file_nofilt",
            query: params.keys.sorted()
                .map { ($0, params[$0] ?? "") })
        else { throw KugouError.invalidResponse }
        var headers = Self.baseHeaders(auth: auth)
        headers["User-Agent"] = Self.h5UA
        if let router { headers["x-router"] = router }
        let json = try await requestJSON(
            url: url, headers: headers)
        if json["status"] != nil,
           KugouJSON.num(json, "status") == 0 {
            let failure = Self.gatewayFailure(json)
            noteRefreshProbe(
                "gateway h5 fail code=\(failure.code)"
                + " path=/pubsongs/v2/get_other_list_file_nofilt")
            if failure.isAuth {
                throw KugouError.tokenExpired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            throw KugouError.network(
                (failure.message.isEmpty
                    ? "酷狗网关返回失败" : failure.message)
                + (failure.code != 0
                    ? " code=\(failure.code)" : ""))
        }
        return json
    }

    /// 拉喜欢单全量：认领 → 分页拉全 → 整表反转（服务端
    /// 旧→新、发布新→旧，同 Mineradio）。回带服务端总数
    /// （get_list_all_file 的 count，作收敛对账权威）与认领
    /// 结果（进诊断核对认领没认错单）。
    func likedSongs(
        session: MusicSession
    ) async throws -> (songs: [Song], total: Int,
                       claim: FavoriteListClaim) {
        let auth = Self.auth(for: session)
        guard auth.playbackReady else {
            noteLikedFetchProbe(
                "fail notoken \(Self.authShape(session: session))")
            throw KugouError.authRequired(
                "收藏同步需完整登录（缺 token），请重新登录酷狗")
        }
        do {
            let result = try await likedSongs(auth: auth)
            noteLikedFetchProbe(
                "ok count=\(result.songs.count) total=\(result.total)")
            return result
        } catch KugouError.tokenExpired {
            // v126：过期先静默续期一次，成功以新 auth 重试
            // 原拉取一次；续不上明示重新登录，不回 0 首装正常。
            // v127：每支结局记 lastLikedFetchProbe 设置页露出。
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else {
                noteLikedFetchProbe("fail refresh")
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            do {
                let result = try await likedSongs(auth: refreshed)
                noteLikedFetchProbe(
                    "ok after-refresh count=\(result.songs.count)"
                        + " total=\(result.total)")
                return result
            } catch KugouError.tokenExpired {
                noteLikedFetchProbe("fail retry-expired")
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            } catch {
                noteLikedFetchProbe(
                    "fail retry \(Self.shortError(error))")
                throw error
            }
        } catch {
            noteLikedFetchProbe("fail \(Self.shortError(error))")
            throw error
        }
    }

    private func likedSongs(
        auth: KugouAuth
    ) async throws -> (songs: [Song], total: Int,
                       claim: FavoriteListClaim) {
        guard let claim = try await claimFavoriteList(auth: auth)
        else {
            throw KugouError.network("未找到酷狗「我喜欢」歌单")
        }
        let fetched = try await fetchAllLikedEntries(
            auth: auth, listId: claim.listId)
        lastLikedEntryProbe = Self.likedEntryProbe(
            fetched.items.first)
        var songs = fetched.items.compactMap { item in
            self.songFromPlaylistItem(item)
        }
        songs.reverse()
        let total = fetched.total > 0 ? fetched.total : fetched.items.count
        return (songs, total, claim)
    }

    /// 喜欢指纹（快轮询判变用）：一次 get_all_list 认领，
    /// 指纹 = 单 id + 该单自报总数——新收藏/取消必落在总数
    /// 上；等量换歌的漏检由 30 秒全量兜底兜（与 QQ 指纹
    /// 同级的已知局限）。半登录/认领失败回 nil（该槽跳过）。
    func likedFingerprint(session: MusicSession) async -> String? {
        let auth = Self.auth(for: session)
        guard auth.playbackReady else { return nil }
        do {
            let claim = try await claimFavoriteList(auth: auth)
            guard let claim else { return nil }
            return "id\(claim.listId)|c\(claim.total)"
        } catch KugouError.tokenExpired {
            // v126：指纹路遇过期同样续期一次再认领（30 秒
            // 抑制窗防与全量同步连环续）；续不上回 nil 跳过
            // 本槽，全量路会明示重新登录。
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else { return nil }
            let claim: FavoriteListClaim?
            do {
                claim = try await claimFavoriteList(auth: refreshed)
            } catch {
                return nil
            }
            guard let claim else { return nil }
            return "id\(claim.listId)|c\(claim.total)"
        } catch {
            return nil
        }
    }

    /// 在一批条目里按 hash 找 fileid（顺手把扫到的条目全
    /// 入缓存）；命中回 fileid、未命中回 nil。
    private func matchFileId(
        in items: [[String: Any]], hash: String
    ) -> String? {
        var found: String?
        for item in items {
            let itemHash = Self.firstText(
                item, ["hash", "FileHash"]).lowercased()
            let fileId = Self.firstText(item, ["fileid", "file_id"])
            guard !itemHash.isEmpty, !fileId.isEmpty else { continue }
            fileIdByHash[itemHash] = fileId
            if itemHash == hash { found = fileId }
        }
        return found
    }

    /// 按 hash 找 fileid（删收藏与写后复查共用）：缓存优先；
    /// 未命中按 Mineradio 的查法扫最新侧 ≤6 页（服务端序
    /// 旧→新，新收藏在末页——从末页往前扫，与 Mineradio
    /// fetchKugouFavoriteHashSet 的末页起序、findFileId 的
    /// 分页窗口同义）。拉取失败回 nil（未知，调用方按各自
    /// 语义处理）。
    private func scanFileId(
        auth: KugouAuth, listId: String, hash: String,
        totalHint: Int
    ) async -> String? {
        let target = hash.lowercased()
        if let cached = fileIdByHash[target] { return cached }
        var total = totalHint
        var firstPageChecked = false
        if total <= 0 {
            guard let first = try? await fetchLikedPage(
                auth: auth, listId: listId, page: 1) else {
                return nil
            }
            total = first.total
            firstPageChecked = true
            if let hit = matchFileId(in: first.items, hash: target) {
                return hit
            }
            if first.items.count < 50 { return nil }
        }
        let totalPages = max(1, (total + 49) / 50)
        var scanned = 0
        var page = totalPages
        while page >= 1, scanned < 6 {
            if page == 1, firstPageChecked { break }
            guard let chunk = try? await fetchLikedPage(
                auth: auth, listId: listId, page: page) else {
                break
            }
            scanned += 1
            if let hit = matchFileId(in: chunk.items, hash: target) {
                return hit
            }
            if chunk.items.isEmpty { break }
            page -= 1
        }
        return nil
    }

    /// 加收藏一发（add_song，形状照 B.1.4 / Mineradio
    /// handleKugouAddSongToList——v90 与 Mineradio 2.2.0
    /// 明文逐字段复核：端点 / POST / x-router / 公共参数
    /// / 签名输入 / body 字段序与类型 / resource 字段全
    /// 同，无差异；见 V90-NOTES）。v90：改走写路请求，
    /// 回紧凑回包形（原文已落盘 lastWriteRawProbe）。
    /// album_id / mixsongid 取歌曲自带的酷狗字段——搜索
    /// 条目映射时已按 Mineradio 同链落盘（AlbumID /
    /// MixSongID 优先纯数字），与 Mineradio 从 track 对
    /// 象现取同源；两者皆缺时 Mineradio 同样发 0。
    private func addSong(
        auth: KugouAuth, claim: FavoriteListClaim,
        song: Song, hash: String
    ) async throws -> String {
        let durationMs: Int64 = song.duration > 1000
            ? Int64(song.duration.rounded())
            : Int64((song.duration * 1000).rounded())
        let resource = Self.jsonObject([
            ("number", "1"),
            ("name", Self.jsonString(song.title)),
            ("hash", Self.jsonString(hash)),
            ("size", "0"),
            ("sort", "0"),
            ("timelen", String(durationMs)),
            ("bitrate", "0"),
            ("album_id", String(Int64(song.kugouAlbumID ?? "") ?? 0)),
            ("mixsongid",
             String(Int64(song.kugouAlbumAudioID ?? "") ?? 0)),
        ])
        return try await h5GatewayWriteRequest(
            path: "/v6/add_song",
            extraParams: [
                "last_time": String(
                    Int64(Date().timeIntervalSince1970)),
                "last_area": "gztx",
                "userid": auth.userid,
                "token": auth.token,
            ],
            bodyPairs: [
                ("userid", String(Int64(auth.userid) ?? 0)),
                ("token", Self.jsonString(auth.token)),
                ("listid", Self.jsonID(claim.listId)),
                ("list_ver", "0"),
                ("type", "0"),
                ("slow_upload", "1"),
                ("scene", Self.jsonString("false;null")),
                ("data", "[" + resource + "]"),
            ],
            auth: auth, isAdd: true)
    }

    /// 删收藏一发（delete_songs，按 fileid 删，形状照
    /// Mineradio handleKugouRemoveSongFromList）。v90：
    /// 同 addSong 改走写路请求、回紧凑回包形。
    private func deleteSong(
        auth: KugouAuth, claim: FavoriteListClaim, fileId: String
    ) async throws -> String {
        let entry = Self.jsonObject([
            ("fileid", Self.jsonID(fileId)),
        ])
        return try await h5GatewayWriteRequest(
            path: "/v4/delete_songs",
            extraParams: [:],
            bodyPairs: [
                ("listid", Self.jsonID(claim.listId)),
                ("userid", String(Int64(auth.userid) ?? 0)),
                ("token", Self.jsonString(auth.token)),
                ("type", "0"),
                ("list_ver", "0"),
                ("data", "[" + entry + "]"),
            ],
            auth: auth, isAdd: false)
    }

    /// v90：写后复查（硬化版，替代旧单发 scanFileId 判读）
    /// ——绕缓存、全量分页扫（按总数 / 短页收口，不设 6
    /// 页上限）、按 hash 在不在判；首查不符隔约 2 秒、
    /// 3 秒各复查一次（写落库可能迟到，QQ 教训），三查
    /// 皆不符才判未生效。单页拉取失败按「不在」计入当查
    /// （重试兜瞬时失败）。
    private func verifyCollectedState(
        auth: KugouAuth, listId: String, hash: String,
        wantPresent: Bool
    ) async -> Bool {
        for attempt in 0..<3 {
            if attempt == 1 {
                try? await Task.sleep(
                    nanoseconds: 2_000_000_000)
            } else if attempt == 2 {
                try? await Task.sleep(
                    nanoseconds: 3_000_000_000)
            }
            let present = await likedListContains(
                auth: auth, listId: listId, hash: hash)
            if present == wantPresent { return true }
        }
        return false
    }

    /// 全量扫喜欢单判 hash 在不在（绕缓存）：逐页拉全，
    /// 命中即回 true 并顺手回填 fileid 缓存（matchFileId
    /// 副作用）；hash 在但 fileid 空的条目再裸比一遍兜底。
    private func likedListContains(
        auth: KugouAuth, listId: String, hash: String
    ) async -> Bool {
        let target = hash.lowercased()
        var total = 0
        for page in 1...500 {
            guard let chunk = try? await fetchLikedPage(
                auth: auth, listId: listId, page: page,
                bypassCache: true) else {
                return false
            }
            if page == 1 { total = chunk.total }
            if matchFileId(in: chunk.items, hash: target) != nil {
                return true
            }
            if chunk.items.contains(where: {
                Self.firstText($0, ["hash", "FileHash"])
                    .lowercased() == target
            }) {
                return true
            }
            if chunk.items.isEmpty || chunk.items.count < 50 {
                break
            }
            if total > 0, page * 50 >= total { break }
        }
        return false
    }

    private static func shortError(_ error: Error) -> String {
        String(error.localizedDescription.prefix(40))
    }

    /// 收藏 / 取消收藏真写（favInstant 通路调用）：认领 →
    /// 发写 → **写后复查判成败**（回包码只作进复查的门票，
    /// 同 QQ 教训：服务器回成功不等于落库）。
    /// - 加：发 add_song 后扫最新侧复查 hash 在不在单内，
    ///   不在即抛错（上层回滚乐观态 + 提示）。
    /// - 删：先按 hash 找 fileid（缓存/扫 ≤6 页），找不到
    ///   按「已不在列表」达成处理不误报失败（设计 B.2）；
    ///   发 delete_songs 后复查 hash 已消失才算成。
    /// 半登录（无 token）直接抛「需完整登录」，绝不假写。
    func setCollected(
        song: Song, collected: Bool, session: MusicSession
    ) async throws {
        let auth = Self.auth(for: session)
        do {
            try await setCollectedAttempt(
                song: song, collected: collected, auth: auth)
        } catch KugouError.tokenExpired {
            // v126：收藏写遇过期续期一次再整路重试；
            // 续不上明示重新登录（上层回滚乐观态）。
            guard let refreshed = await refreshTokenOnce(
                auth: auth, session: session)
            else {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
            do {
                try await setCollectedAttempt(
                    song: song, collected: collected,
                    auth: refreshed)
            } catch KugouError.tokenExpired {
                throw KugouError.authRequired(
                    "酷狗登录已过期，请重新登录酷狗音乐")
            }
        }
    }

    private func setCollectedAttempt(
        song: Song, collected: Bool, auth: KugouAuth
    ) async throws {
        let hash = song.id
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard !hash.isEmpty else {
            throw KugouError.network("酷狗歌曲缺少 hash，无法同步收藏")
        }
        guard auth.playbackReady else {
            throw KugouError.authRequired(
                "酷狗收藏同步需完整登录（缺 token），请重新登录酷狗")
        }
        guard let claim = try await claimFavoriteList(auth: auth)
        else {
            throw KugouError.network(
                "未找到酷狗「我喜欢」歌单，无法同步收藏")
        }
        let claimText = "认领「\(claim.name)」#\(claim.listId)"
            + " 总数\(claim.total)"
        if collected {
            let compact: String
            do {
                compact = try await addSong(
                    auth: auth, claim: claim, song: song, hash: hash)
            } catch {
                lastCollectionProbe = "上次收：\(claimText)"
                    + " 发失败 \(Self.shortError(error))"
                throw error
            }
            fileIdByHash[hash] = nil
            // v90：复查硬化——绕缓存、全量扫、三查（即时 /
            // +2s / +3s）皆不在才判未生效（旧版单发即时扫
            // ≤6 页，写迟到或读到旧副本都会误杀，v89 设备
            // 实证收藏被误判回滚）。
            let found = await verifyCollectedState(
                auth: auth, listId: claim.listId, hash: hash,
                wantPresent: true)
            if found {
                lastCollectionProbe = "上次收：\(claimText)"
                    + " 发OK \(compact) 复查在"
            } else {
                lastCollectionProbe = "上次收：\(claimText)"
                    + " 发OK \(compact) 复查不在"
                throw KugouError.network(
                    "酷狗收藏未生效（复查不在喜欢单内）")
            }
        } else {
            guard let fileId = await scanFileId(
                auth: auth, listId: claim.listId, hash: hash,
                totalHint: claim.total) else {
                lastUncollectProbe = "上次取消：\(claimText) 已不在列表"
                return
            }
            let compact: String
            do {
                compact = try await deleteSong(
                    auth: auth, claim: claim, fileId: fileId)
            } catch {
                lastUncollectProbe = "上次取消：\(claimText)"
                    + " 发失败 \(Self.shortError(error))"
                throw error
            }
            fileIdByHash[hash] = nil
            // v90：删后复查同硬化（绕缓存、全量、三查）。
            let gone = await verifyCollectedState(
                auth: auth, listId: claim.listId, hash: hash,
                wantPresent: false)
            if !gone {
                lastUncollectProbe = "上次取消：\(claimText)"
                    + " 发OK \(compact) 复查仍在"
                throw KugouError.network(
                    "酷狗取消收藏未生效（复查仍在喜欢单内）")
            }
            lastUncollectProbe = "上次取消：\(claimText)"
                + " 发OK \(compact) 复查已删"
        }
    }
}

private enum KugouJSON {
    static func obj(_ dict: [String: Any]?, _ key: String) -> [String: Any] {
        (dict?[key] as? [String: Any]) ?? [:]
    }

    static func arr(_ dict: [String: Any]?, _ key: String) -> [[String: Any]] {
        (dict?[key] as? [[String: Any]]) ?? []
    }

    /// 字符串取数：String 原样；NSNumber 取其字符串形（整数不带小数点）。
    static func str(_ dict: [String: Any]?, _ key: String) -> String {
        guard let value = dict?[key] else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    static func num(_ dict: [String: Any]?, _ key: String) -> Int64 {
        guard let value = dict?[key] else { return 0 }
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) ?? 0 }
        return 0
    }

    static func bool(_ dict: [String: Any]?, _ key: String) -> Bool {
        guard let value = dict?[key] else { return false }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let string = value as? String {
            return ["true", "1", "yes"].contains(string.lowercased())
        }
        return false
    }

    static func parse(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
