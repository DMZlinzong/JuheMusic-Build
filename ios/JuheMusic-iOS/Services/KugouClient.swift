import CryptoKit
import Foundation

/// 酷狗音乐（v83，第四音源，一期）：按移植设计 B（PORT-DESIGN-
/// QQ-KUGOU.md）+ Mineradio 2.2.0 的 kugou-api.js 逐项复现。
/// 登录 = 官网登录页收割（KugouWebLoginView 在 www.kugou.com
/// 官方页里完成登录后收割 cookie，LoginService 落盘）；本类
/// 负责 cookie 解析（extractKugouAuth）、搜索（无签名）、
/// 取址三路（H5 网关签名路 + 移动老口 + Web 口，均 Mineradio
/// 原形状）、歌词（krcs 无授权口）。
/// 收藏全同步（喜欢单全套）是二期，本类一期不建相应方法；
/// 取址第 4 路安卓网关是三期，安卓盐常量先在常量区收纳。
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

    var errorDescription: String? {
        switch self {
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

    private init() {}

    // MARK: - 常量区（签名细节单点收纳，盐轮换时只改这里，B.4）

    /// H5 网关签名盐（signatureH5Params 两侧包夹）。
    static let h5Salt = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt"
    /// 取址 key 公式盐：key = MD5(hash + 本盐 + appid + mid + userid)。
    static let signKeySalt = "57ae12eb6890223e355ccfcb74edf70d"
    /// 安卓网关签名盐（三期第 4 路取址用，一期先收纳占位）。
    static let androidSalt = "OIlwieks28dk2k092lksi2UIkp"
    static let webAppID = 1014
    static let androidAppID = 1005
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
        let topToken = first(obj, ["token", "Token", "t", "T"])
        auth.token = topToken.isEmpty
            ? first(kugoo, ["t", "token"]) : topToken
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
        let auth = Self.auth(for: session)
        guard let url = Self.makeURL(
            "https://songsearch.kugou.com/song_search_v2",
            query: [
                ("keyword", keyword),
                ("page", "1"),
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
        return lists.compactMap(Self.song(fromSearchItem:))
    }

    /// mapKugouSearchItem 移植：FileHash 主键；歌手取 Singers
    /// 数组拼 " / "、退 SingerName；封面 Image 的 {size} 占位
    /// 换 240；音质链三 hash 与 album_id / album_audio_id 落
    /// Song 酷狗字段。歌名空或 hash 空的条目丢弃。
    static func song(fromSearchItem item: [String: Any]) -> Song? {
        let hash = QishuiJSON.str(item, "FileHash")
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
            ? stripHtml(QishuiJSON.str(item, "SingerName"))
            : artistNames.joined(separator: " / ")
        let albumID = QishuiJSON.str(item, "AlbumID")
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
            cover = QishuiJSON.str(transParam, "union_cover")
        }
        cover = cover.replacingOccurrences(of: "{size}", with: "240")
        let albumName = stripHtml(QishuiJSON.str(item, "AlbumName"))
        var song = Song(
            id: hash,
            title: name,
            artist: artist,
            album: albumName.isEmpty ? nil : albumName,
            source: .kugou,
            duration: TimeInterval(QishuiJSON.num(item, "Duration")),
            coverURL: cover.isEmpty ? nil : URL(string: cover)
        )
        song.kugouAlbumID = albumID.isEmpty ? nil : albumID
        song.kugouAlbumAudioID = albumAudioID.isEmpty ? nil : albumAudioID
        let hq = QishuiJSON.str(item, "HQFileHash")
        let sq = QishuiJSON.str(item, "SQFileHash")
        let res = QishuiJSON.str(item, "ResFileHash")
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
            let value = QishuiJSON.str(dict, key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    // MARK: - 取址（三路串行回退，B.1.3 一期三路）

    /// 一路取址的结局：拿到地址 / 被受限（带分类与原文）/ 无结果。
    private enum PlayOutcome {
        case url(String, level: String)
        case restricted(message: String, vip: Bool, login: Bool)
        case miss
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
        let candidates = Self.hashCandidates(song: song, quality: quality)
        guard !candidates.isEmpty else {
            throw KugouError.noPlayURL("缺少酷狗歌曲 hash")
        }
        var lastRestricted: (message: String, vip: Bool, login: Bool)?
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
            case .miss:
                break
            }
        }
        if let last = lastRestricted {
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
        let playURL = Self.pickPlayUrl(json)
        if QishuiJSON.num(json, "status") == 1, !playURL.isEmpty {
            return .url(playURL, level: level)
        }
        let errMsg = Self.firstText(json, ["error", "msg"])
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
        let playURL = Self.firstText(json, ["url", "backup_url"])
        if QishuiJSON.num(json, "status") == 1, !playURL.isEmpty {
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
        let data = json["data"] as? [String: Any]
        let playURL = Self.firstText(data, ["play_url", "play_backup_url"])
        if QishuiJSON.num(json, "status") == 1, !playURL.isEmpty {
            let bitrate = QishuiJSON.num(data, "bitrate")
            let level = bitrate >= 900
                ? "lossless" : (bitrate >= 300 ? "exhigh" : "standard")
            return .url(
                playURL.replacingOccurrences(of: "\\/", with: "/")
                    .trimmingCharacters(in: .whitespaces),
                level: level)
        }
        let topErr = Self.firstText(json, ["error", "msg"])
        let errMsg = topErr.isEmpty ? QishuiJSON.str(data, "msg") : topErr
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
              !QishuiJSON.str(candidate, "id").isEmpty else {
            return ""
        }
        guard let downloadURL = Self.makeURL(
            "https://krcs.kugou.com/download",
            query: [
                ("ver", "1"),
                ("client", "pc"),
                ("id", QishuiJSON.str(candidate, "id")),
                ("accesskey", QishuiJSON.str(candidate, "accesskey")),
                ("fmt", "lrc"),
                ("charset", "utf8"),
            ]) else {
            return ""
        }
        let lyricJSON = try await requestJSON(
            url: downloadURL, headers: headers)
        return Self.decodeLyricContent(
            QishuiJSON.str(lyricJSON, "content"))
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
}
