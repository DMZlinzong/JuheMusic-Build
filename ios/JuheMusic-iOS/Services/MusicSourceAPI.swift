import Foundation

/// 音源错误。对标安卓侧的异常语义：
/// - `audioUnavailable` / `notFound` / `noURLReturned`：安卓侧这些异常的 message
///   为 null，对话框只能显示兜底文案“下载失败，请重试”；iOS 侧同样映射到这句，
///   但内部保留真实错误类型供诊断（见 `displayMessage` 与 `diagnosticDescription`）。
enum SourceError: LocalizedError, Equatable {
    /// 音源配置未填（见 SourceConfiguration 的注释）。
    case notConfigured(String)
    /// 音频不可用（对标安卓 AudioUnavailable，message 为 null）。
    case audioUnavailable
    case notFound
    case unauthorized
    case httpStatus(Int)
    case invalidResponse
    /// 取到了响应，但里面没有可用的播放地址（对标安卓 url 为空抛出的 ApiException）。
    case noURLReturned
    case network(Error)

    static func == (lhs: SourceError, rhs: SourceError) -> Bool {
        switch (lhs, rhs) {
        case (.notConfigured(let a), .notConfigured(let b)): return a == b
        case (.audioUnavailable, .audioUnavailable),
             (.notFound, .notFound),
             (.unauthorized, .unauthorized),
             (.invalidResponse, .invalidResponse),
             (.noURLReturned, .noURLReturned): return true
        case (.httpStatus(let a), .httpStatus(let b)): return a == b
        case (.network, .network): return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured(let what): return "音源未配置：\(what)"
        case .audioUnavailable: return "该歌曲暂无可播放音频"
        case .notFound: return "未找到该歌曲"
        case .unauthorized: return "登录已过期，请重新登录"
        case .httpStatus(let code): return "服务器返回 \(code)"
        case .invalidResponse: return "服务器返回了无法解析的数据"
        case .noURLReturned: return "未取到播放地址"
        case .network(let error): return error.localizedDescription
        }
    }

    /// 显示给用户的文案。无 message 的错误只显示兜底句（与安卓侧一致）。
    var displayMessage: String {
        switch self {
        case .audioUnavailable, .notFound, .noURLReturned:
            return "下载失败，请重试"
        case .unauthorized:
            return "登录已过期，请重新登录"
        case .httpStatus(let code):
            return "下载服务器返回 \(code)，请重试"
        case .notConfigured(let what):
            return what
        default:
            return errorDescription ?? "下载失败，请重试"
        }
    }

    /// 诊断用文本（写日志 / 下载诊断文件用，不含任何账号与 token）。
    var diagnosticDescription: String {
        "[\(String(describing: type(of: self)))] \(errorDescription ?? "无错误信息")"
    }
}

/// 音源请求配置：所有上游地址集中在一处。
///
/// 已核实（安卓 smali，见 README §音源请求核对清单）：
/// - 网易走开发者自己的中继：`https://api.bileizhen.top/api/netease`，
///   路径 `ncm/song/url`（NeteaseGateway.smali 里按此前缀分流；
///   同组还有 ncm/mv/url、ncm/video/url、ncm/song/cloud/download）。
/// - QQ 路径 `song/url`、`song/url/v1`（QqMusicRepository.smali、
///   QqDirectMusicClient$call$2.smali）；QQ 歌词
///   `https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg`。
/// - 请求统一带 `level` 参数（auto / standard / exhigh），AUTO 即“自动最高”。
///
/// 待首次联调时核对（已在代码里标出）：NetEase 与 QQ 的 `level` 之外
/// 具体查询参数名、QQ 解析响应的 JSON 字段。核对方法见 README。
struct SourceConfiguration {
    /// 网易中继根地址（安卓侧 NeteaseGateway 的上游）。
    var neteaseRelayBaseURL: URL
    /// QQ 上游根地址。
    var qqBaseURL: URL
    /// QQ 歌词接口。
    var qqLyricURL: URL

    static let `default` = SourceConfiguration(
        // v2 已核实：安卓侧真正的中继是 cm.bileizhen.top/cm/（CurrentMusicServer）。
        // v1 写的 api.bileizhen.top/api/netease 是错的，实测返回“API 接口不存在”。
        neteaseRelayBaseURL: URL(string: "https://cm.bileizhen.top/cm")!,
        qqBaseURL: URL(string: "https://c.y.qq.com")!,
        qqLyricURL: URL(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
    )
}

/// 音源协议：搜索、取播放地址、取歌词、取推荐。
/// 实现（DefaultMusicSourceAPI）只依赖 URLSession，不依赖任何私有 SDK。
protocol MusicSourceAPI {
    func search(keyword: String, source: MusicSource) async throws -> [Song]
    func resolveURL(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?
    ) async throws -> AudioSource
    func fetchLyrics(song: Song) async throws -> String
    func recommendations(
        source: MusicSource, session: MusicSession?
    ) async throws -> [RecommendationSection]
    /// v21：QQ 登录用户的个人数据区（每日推荐 + 我喜欢），按安卓
    /// QqDirectMusicClient.dailySongs / likedSongs 同款请求。不抛错：
    /// 每一项的成败与服务端 code 都写进 diagnostic，供首页诊断小字显示。
    func qqUserSections(
        session: MusicSession
    ) async -> (sections: [RecommendationSection], diagnostic: String)
}

/// 默认实现：URLSession 直连上游。
/// 请求头与安卓侧下载 fetch 保持一致：只带 `Accept-Encoding: identity`
///（安卓 MediaDownloadTransfer.fetch 就是只带这一个头的 plain OkHttp GET），
/// 登录态用 session 的 credential 作 Cookie（不写进任何日志）。
final class DefaultMusicSourceAPI: MusicSourceAPI {
    private let session: URLSession
    private let config: SourceConfiguration

    init(session: URLSession = .shared, config: SourceConfiguration = .default) {
        self.session = session
        self.config = config
    }

    // MARK: - 搜索

    func search(keyword: String, source: MusicSource) async throws -> [Song] {
        // 搜索端点未在安卓 smali 中核实：见 README §音源请求核对清单。
        // 这里按两家上游的常规搜索路径构造，首次联调时以安卓侧实际请求为准，
        // 只改 SourceEndpoints.searchPath 一处即可。
        let request = try SourceEndpoints.searchRequest(
            keyword: keyword, source: source, config: config
        )
        let data = try await perform(request)
        return try SearchResponseDecoder.songs(from: data, source: source)
    }

    // MARK: - 取播放地址（核心：按安卓侧构造方式复现）

    func resolveURL(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?
    ) async throws -> AudioSource {
        // QQ：v22 走 musicu.fcg UrlGetVkey 安卓同款（见 qqResolveRequest）。
        // 网易：中继 ncm/song/url，level=auto。
        // allowDolby 对应安卓侧的 supportsDolby：AUTO/DOLBY 时播放侧为 true，
        // 下载侧此前恒 false 是 v2 之前下载失败的原因之一；iOS 侧与播放侧一致。
        // v22：全程写播放诊断（音源 / 服务端 code / 是否取到地址 / host / 失败
        // 原因）到 PlaybackDiagnosticCenter，播放页小字展示——v21 之前取址失败
        // 被 PlaybackService 静默吞掉，用户只能报「没反应」。
        let request: URLRequest
        do {
            request = try SourceEndpoints.resolveRequest(
                song: song, quality: quality, allowDolby: allowDolby,
                session: session, config: config
            )
        } catch {
            PlaybackDiagnosticCenter.shared.record(
                "\(song.source.displayName) 取址失败：请求构造失败（\(error.localizedDescription)）"
            )
            throw error
        }
        let data: Data
        do {
            data = try await perform(request)
        } catch {
            PlaybackDiagnosticCenter.shared.record(
                "\(song.source.displayName) 取址失败：\(error.localizedDescription)"
            )
            throw error
        }
        let audio = try SourceResponseDecoder.audioSource(
            from: data, song: song, quality: quality, allowDolby: allowDolby
        )
        PlaybackDiagnosticCenter.shared.record(
            Self.resolveDiagnostic(song: song, data: data, audio: audio)
        )
        guard let audio else {
            // 响应里没有可用地址：对标安卓 url 为空抛出的无 message 异常。
            throw SourceError.noURLReturned
        }
        return audio
    }

    /// v22：一次取址尝试的诊断行：音源 + 服务端 code + 是否取到地址（+host）。
    private static func resolveDiagnostic(
        song: Song, data: Data, audio: AudioSource?
    ) -> String {
        let sourceName = song.source.displayName
        guard let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return "\(sourceName) 取址：响应不是 JSON"
        }
        var codeText = "code=?"
        switch song.source {
        case .qq:
            let req = (json["music.vkey.GetVkey.UrlGetVkey"] as? [String: Any])
                ?? (json["req_0"] as? [String: Any])
            if let code = (req?["code"] as? Int) ?? (json["code"] as? Int) {
                codeText = "code=\(code)"
            }
        case .netease:
            if let code = json["code"] as? Int {
                codeText = "code=\(code)"
            }
        }
        if let audio {
            let host = audio.url.host ?? "本地文件"
            return "\(sourceName) 取址 \(codeText)，已取到地址（\(host)）"
        }
        return "\(sourceName) 取址 \(codeText)，未取到地址"
    }

    // MARK: - 歌词

    func fetchLyrics(song: Song) async throws -> String {
        let request = try SourceEndpoints.lyricsRequest(song: song, config: config)
        let data = try await perform(request)
        // QQ 歌词接口返回 JSON（含 base64 的 lyric 字段）；网易走中继的 lyric 文本。
        // 两种都按“能解出 LRC 文本就返回，否则抛 invalidResponse”处理。
        if let text = SourceResponseDecoder.lyricText(from: data, source: song.source),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        throw SourceError.invalidResponse
    }

    // MARK: - 推荐

    func recommendations(
        source: MusicSource, session: MusicSession?
    ) async throws -> [RecommendationSection] {
        // v21：QQ 已登录走用户数据区（每日推荐 + 我喜欢）；未登录仍抛
        // notConfigured 走本地兜底（RecommendationsService 会给出诊断文案）。
        if source == .qq, let session {
            return await qqUserSections(session: session).sections
        }
        let request = try SourceEndpoints.recommendationsRequest(source: source, config: config)
        let data = try await perform(request)
        return try SearchResponseDecoder.recommendationSections(from: data, source: source)
    }

    // MARK: - QQ 用户数据（v21，每日推荐 + 我喜欢）

    /// 安卓 dailySongs + likedSongs 的 iOS 镜像：两项各自独立成败，
    /// 结果区按 [每日推荐, 我喜欢] 顺序组装，诊断逐项写明成败与原因。
    func qqUserSections(
        session: MusicSession
    ) async -> (sections: [RecommendationSection], diagnostic: String) {
        var sections: [RecommendationSection] = []
        var lines: [String] = []
        let daily = await qqDailySongs(session: session)
        lines.append(daily.diagnostic)
        if !daily.songs.isEmpty {
            sections.append(RecommendationSection(
                title: "每日推荐",
                items: daily.songs.map {
                    RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
                }
            ))
        }
        let liked = await qqLikedSongs(session: session)
        lines.append(liked.diagnostic)
        if !liked.songs.isEmpty {
            sections.append(RecommendationSection(
                title: "我喜欢",
                items: liked.songs.map {
                    RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
                }
            ))
        }
        return (sections, lines.joined(separator: "；"))
    }

    /// 每日推荐（安卓 dailySongs）：先 RecommendFeed 取每日歌单卡的 dissid，
    /// 再用 DissInfo 拉这个歌单的歌。
    private func qqDailySongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        let feed = await qqCGICall(
            module: "music.recommend.RecommendFeed", method: "get_recommend_feed",
            param: [
                "direction": 0, "page": 1,
                "v_cache": [Any](), "v_uniq": [Any](), "s_num": 0,
            ],
            session: session
        )
        guard let feedData = feed.data else {
            return ([], "每日推荐失败：\(feed.failure ?? "未知原因")")
        }
        guard let dissid = Self.qqDailyDissID(from: feedData) else {
            return ([], "每日推荐失败：推荐流里没找到每日歌单卡")
        }
        let diss = await qqDissSongs(disstid: dissid, session: session, limit: 30)
        guard let songs = diss.songs else {
            return ([], "每日推荐失败：歌单 \(dissid) \(diss.failure ?? "未知原因")")
        }
        if songs.isEmpty {
            return ([], "每日推荐失败：歌单 \(dissid) 返回 0 首（可能尚未生成或已过期）")
        }
        return (songs, "每日推荐成功：\(songs.count) 首（歌单 \(dissid)）")
    }

    /// 我喜欢（安卓 likedSongs）：DissInfo 的固定目录 dirid=201 就是“我喜欢”，
    /// disstid=0；enc_host_uin 必须带 encryptUin，缺失时按安卓同款文案报错，
    /// 不发注定失败的请求。
    private func qqLikedSongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        guard let encryptUin = session.qqEncryptUin, !encryptUin.isEmpty else {
            return ([], "我喜欢失败：会话缺少加密账号标识（encryptUin），请退出 QQ 后重新扫码登录")
        }
        let result = await qqCGICall(
            module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
            param: [
                "disstid": 0, "dirid": 201, "tag": true,
                "song_begin": 0, "song_num": 100,
                "userinfo": true, "orderlist": true, "onlysonglist": true,
                "enc_host_uin": encryptUin,
            ],
            session: session
        )
        guard let data = result.data else {
            return ([], "我喜欢失败：\(result.failure ?? "未知原因")")
        }
        let songs = Self.qqSongs(fromDissData: data)
        return (songs, "我喜欢成功：\(songs.count) 首")
    }

    /// 拉一个普通歌单（DissInfo CgiGetDiss，disstid 为歌单号）。
    /// 参数形状与 likedSongs 相同；encryptUin 有就带（每日歌单在旧会话上
    /// 没有 encryptUin 时也先试一次不带的）。
    private func qqDissSongs(
        disstid: String, session: MusicSession, limit: Int
    ) async -> (songs: [Song]?, failure: String?) {
        var param: [String: Any] = [
            "disstid": Int(disstid) ?? 0, "tag": true,
            "song_begin": 0, "song_num": limit,
            "userinfo": true, "orderlist": true, "onlysonglist": true,
        ]
        if let encryptUin = session.qqEncryptUin, !encryptUin.isEmpty {
            param["enc_host_uin"] = encryptUin
        }
        let result = await qqCGICall(
            module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
            param: param, session: session
        )
        guard let data = result.data else { return (nil, result.failure) }
        return (Self.qqSongs(fromDissData: data), nil)
    }

    /// 一次安卓 cgi 语义的调用：返回 req 对象的 data；失败时 failure 带
    /// 服务端 code 或具体原因（进诊断行，不吞）。
    private func qqCGICall(
        module: String, method: String, param: [String: Any], session: MusicSession
    ) async -> (data: [String: Any]?, failure: String?) {
        let request: URLRequest
        do {
            request = try SourceEndpoints.qqCGIRequest(
                module: module, method: method, param: param, session: session
            )
        } catch {
            return (nil, "请求构造失败")
        }
        let data: Data
        do {
            data = try await perform(request)
        } catch let error as SourceError {
            return (nil, error.errorDescription ?? "请求失败")
        } catch {
            return (nil, error.localizedDescription)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "响应不是 JSON")
        }
        let key = "\(module).\(method)"
        let req = (json[key] as? [String: Any]) ?? (json["req_0"] as? [String: Any])
        guard let req else {
            let topCode = (json["code"] as? Int).map { "（顶层 code=\($0)）" } ?? ""
            return (nil, "响应缺少 \(key)\(topCode)")
        }
        let code = (req["code"] as? Int) ?? (req["ret"] as? Int)
        if let code, code != 0 {
            return (nil, "服务端 code=\(code)")
        }
        guard let reqData = req["data"] as? [String: Any] else {
            return (nil, "响应缺少 data")
        }
        return (reqData, nil)
    }

    /// DissInfo 响应 data.songlist → [Song]（条目可能是裸歌曲对象，
    /// 也可能包了一层 "song"，两种都认）。
    private static func qqSongs(fromDissData data: [String: Any]) -> [Song] {
        let list = data["songlist"] as? [[String: Any]] ?? []
        return list.compactMap { entry in
            Song(from: (entry["song"] as? [String: Any]) ?? entry, source: .qq)
        }
    }

    /// 从 RecommendFeed 的 data 里找每日歌单卡的 dissid（安卓 findDailyCard +
    /// identifier(id/tid/dissid) 的镜像）：遍历 v_shelf → v_niche → v_card，
    /// 先挑标题含「每日」/subtype 含 daily 的卡，再退到第一张有合法歌单号的卡。
    /// 合法歌单号 = 匹配 ^[1-9][0-9]{0,19}$。
    private static func qqDailyDissID(from feedData: [String: Any]) -> String? {
        var cards: [[String: Any]] = []
        func collectCards(from dict: [String: Any]) {
            if let arr = dict["v_card"] as? [[String: Any]] {
                cards.append(contentsOf: arr)
            }
            if let shelves = dict["v_shelf"] as? [[String: Any]] {
                for shelf in shelves {
                    if let niches = shelf["v_niche"] as? [[String: Any]] {
                        for niche in niches { collectCards(from: niche) }
                    }
                    collectCards(from: shelf)
                }
            }
        }
        collectCards(from: feedData)
        func dissID(of card: [String: Any]) -> String? {
            for key in ["id", "tid", "dissid"] {
                if let value = card[key] as? String, Self.isNumericDissID(value) { return value }
                if let value = card[key] as? Int, value > 0 { return String(value) }
            }
            return nil
        }
        for card in cards {
            let title = (card["title"] as? String) ?? ""
            let subtype = (card["subtype"] as? String) ?? ""
            if title.contains("每日") || subtype.lowercased().contains("daily"),
               let id = dissID(of: card) {
                return id
            }
        }
        for card in cards {
            if let id = dissID(of: card) { return id }
        }
        return nil
    }

    private static func isNumericDissID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 20,
              let first = value.first, first >= "1", first <= "9" else { return false }
        return value.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    // MARK: - 传输

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SourceError.network(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.invalidResponse
        }
        switch http.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            // 对标安卓 call 里的 Unauthorized / 会话刷新失败（null message）。
            throw SourceError.unauthorized
        case 404:
            throw SourceError.notFound
        default:
            throw SourceError.httpStatus(http.statusCode)
        }
    }
}

/// 各音源的请求构造（路径 + 参数 + 请求头），集中在一处，方便联调时一次性改对。
enum SourceEndpoints {

    /// 搜索请求。路径已核实（v2 实测）：
    /// QQ 走 c.y.qq.com/soso/fcgi-bin/client_search_cp；网易走中继 ncm/cloudsearch。
    static func searchRequest(
        keyword: String, source: MusicSource, config: SourceConfiguration
    ) throws -> URLRequest {
        switch source {
        case .qq:
            return try get(
                base: config.qqBaseURL, path: "soso/fcgi-bin/client_search_cp",
                query: ["w": keyword, "format": "json", "n": "20", "p": "1"],
                session: nil
            )
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/cloudsearch",
                query: ["keywords": keyword, "type": "1", "limit": "20"],
                session: nil
            )
        }
    }

    /// 取播放地址请求。
    /// QQ：安卓侧走 `https://u.y.qq.com/cgi-bin/musicu.fcg`（`music.vkey.GetVkey`/`UrlGetVkey`），
    /// v2 实测：匿名请求返回 code 0 但 purl 为空、带 filename 时 10006——QQ 播歌大概率要登录态，
    /// 这里按 smali 原样构造（含登录后的 uin/Cookie），登录前走解析回退链，真机登录后验证。
    /// 网易：中继 `ncm/song/url`，实测未登录返回“未登录”，必须带登录 Cookie。
    static func resolveRequest(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?,
        config: SourceConfiguration
    ) throws -> URLRequest {
        switch song.source {
        case .qq:
            return try qqResolveRequest(
                song: song, quality: quality, session: session
            )
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/song/url",
                query: [
                    "id": song.id,
                    "level": quality.rawValue,
                ],
                session: session
            )
        }
    }

    /// QQ 取播放地址：musicu.fcg POST（v22 改安卓 QqDirectMusicClient.songUrl 原样）。
    /// v21 及之前是网页版拼凑形状：键名 req_0、filename 传字符串、URL 带
    /// g_tk=5381、comm 用 QQDevice.comm（ct=24/cv="0"/platform=yqq.json）且没有
    /// authst——服务端按匿名处理，返回 code=0 但 purl 为空（v2 实测匿名即此
    /// 表现），真机上就是播不了。安卓形状（smali 核实）：
    /// - body 键名 "music.vkey.GetVkey.UrlGetVkey"，裸 URL 无 query；
    /// - param：uin / filename（单元素数组）/ guid / songmid / songtype / ctx；
    /// - comm = 带凭证 common + songUrl 专用 override（见 qqVkeyComm）；
    /// - UA "QQMusic 14090008(android 15)"。
    /// filename = prefix + songmid + mediaMid + "." + ext（QqMusicStreamQuality.filename
    /// 不变）；档位取 AVPlayer 可播子集（安卓含 ogg 候选，iOS 播不了 ogg）：
    /// standard → M500(.mp3)，exhigh/auto → M800(.mp3)，dolby → C400(.m4a)。
    static func qqResolveRequest(
        song: Song, quality: AudioQuality, session: MusicSession?
    ) throws -> URLRequest {
        let (prefix, ext): (String, String) = {
            switch quality {
            case .exhigh, .auto: return ("M800", "mp3")
            case .dolby: return ("C400", "m4a")
            default: return ("M500", "mp3")
            }
        }()
        let mediaMid = song.mediaMid ?? song.id
        let filename = "\(prefix)\(song.id)\(mediaMid).\(ext)"
        let uin = session?.accountID ?? "0"
        let body: [String: Any] = [
            "comm": qqVkeyComm(session: session),
            "music.vkey.GetVkey.UrlGetVkey": [
                "module": "music.vkey.GetVkey",
                "method": "UrlGetVkey",
                "param": [
                    "uin": uin,
                    "filename": [filename],
                    "guid": QQDevice.randomGUID(),
                    "songmid": [song.id],
                    "songtype": [0],
                    "ctx": 0,
                ] as [String: Any],
            ] as [String: Any],
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw SourceError.notConfigured("无法构造 QQ 播放地址请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("QQMusic 14090008(android 15)", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let credential = session?.credential, !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// v22：songUrl 专用 comm（安卓 common(credential) + songUrl override，smali 核实）。
    /// 基础 comm 与用户数据同款（有会话时带 qq/authst/tmeLoginType——缺 authst 会被
    /// 当匿名、purl 为空），再覆盖 cv/v=14090008、chid、QIMEI=""、OpenUDID 系列、
    /// aid 与机型字段（安卓 .line 875–888 的 override 对象逐项对齐）。
    static func qqVkeyComm(session: MusicSession?) -> [String: Any] {
        var comm: [String: Any]
        if let session {
            comm = qqUserDataComm(session: session)
        } else {
            comm = [
                "ct": 11, "cv": 7658, "v": 7658,
                "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
                "tmeAppID": "qqmusic", "format": "json",
                "inCharset": "utf-8", "outCharset": "utf-8", "uid": "0",
            ]
        }
        comm["cv"] = 14090008
        comm["v"] = 14090008
        comm["chid"] = "10003505"
        comm["QIMEI"] = ""
        comm["OpenUDID"] = "abcdef1234567890abcdef1234567890"
        comm["udid"] = "abcdef1234567890abcdef1234567890"
        comm["OpenUDID2"] = "abcdef1234567890abcdef1234567890"
        comm["aid"] = "abcdef1234567890"
        comm["os_ver"] = "15"
        comm["phonetype"] = "MI 6"
        comm["devicelevel"] = "29"
        comm["newdevicelevel"] = "29"
        comm["rom"] = "xiaomi/iarim/sagit:10/eomam.200122.001/7654321:user/release-keys"
        return comm
    }

    /// QQ 音乐扫码登录：CreateQRCode 请求（v11，安卓 QqDirectMusicClient.createMusicAppQr 原样）。
    /// POST musicu.fcg 裸 URL（无 query 参数）；comm 为登录专用（ct 23 / cv 0 / v 7658 +
    /// QIMEI36 + uid "0"），与播放用的 QQDevice.comm 不同；不带 Cookie（未登录）。
    /// 响应 req_0.data：qrcodeID（非空、不含 /+#）与 qrcode（data:image/png;base64,…，逗号后解码即码图）。
    /// v13：请求体键名必须是 "music.login.LoginServer.CreateQRCode"（安卓 cgi 的
    /// module + "." + method，smali ~7506 核实）。v11 用的 req_0 是播放接口的键名，
    /// 登录模块不认——服务端拒单或回包不在 req_0 下，解析失败后静默兜底 ptlogin，
    /// 用户看到的始终是 ptlogin 码（QQ 音乐一扫就跳 QQ 下载页）。响应解析见
    /// LoginService.parseMusicQRCreateResponse（先按本键名、再兼容 req_0）。
    static func qqMusicQRCreateRequest() throws -> URLRequest {
        let body: [String: Any] = [
            "comm": qqLoginComm(tmeLoginType: nil),
            "music.login.LoginServer.CreateQRCode": [
                "module": "music.login.LoginServer",
                "method": "CreateQRCode",
                "param": [
                    "tmeAppID": "qqmusic",
                    "ct": 11,
                    "cv": 7658,
                    "v": 7658,
                ] as [String: Any],
            ] as [String: Any],
        ]
        return try qqLoginMusicRequest(body: body)
    }

    /// QQ 音乐扫码登录：Login 请求（v11，checkMusicAppQr 收到 Authorized 后调用）。
    /// param：musicid（MQTT 推送的 qqmusic_uin）、qrCodeID、token（推送的 qqmusic_key）；
    /// comm 在登录 comm 基础上加 tmeLoginType 6。响应 req_0.data 即 DirectCredential 字段
    ///（musicid / musickey / encryptUin / loginType / openid / refresh_token / access_token /
    /// expired_at / unionid / refresh_key），见 LoginService.qqMusicQRLogin。
    /// v13：请求体键名同 CreateQRCode，改成 "music.login.LoginServer.Login"（安卓 cgi
    /// 的 module + "." + method，~11417 核实；v11 的 req_0 是播放接口的键名）。
    static func qqMusicQRLoginRequest(musicId: Int64, qrCodeID: String, token: String) throws -> URLRequest {
        let body: [String: Any] = [
            "comm": qqLoginComm(tmeLoginType: 6),
            "music.login.LoginServer.Login": [
                "module": "music.login.LoginServer",
                "method": "Login",
                "param": [
                    "musicid": musicId,
                    "qrCodeID": qrCodeID,
                    "token": token,
                ] as [String: Any],
            ] as [String: Any],
        ]
        return try qqLoginMusicRequest(body: body)
    }

    /// QQ 登录专用 comm（安卓 QqDirectMusicClient.common 默认值 + override 合并后）：
    /// CreateQRCode 的 override 是 {ct: 23, cv: 0}；Login 的 override 是 {tmeLoginType: 6}。
    private static func qqLoginComm(tmeLoginType: Int?) -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 7658,
            "v": 7658,
            "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
            "tmeAppID": "qqmusic",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "uid": "0",
        ]
        if tmeLoginType == nil {
            comm["ct"] = 23
            comm["cv"] = 0
        } else if let loginType = tmeLoginType {
            comm["tmeLoginType"] = loginType
        }
        return comm
    }

    /// v21：QQ 用户数据 comm（安卓 QqDirectMusicClient.common(credential) 原样）。
    /// 与登录 comm 的区别：uid/qq 是账号 musicid、authst 是 musickey、
    /// tmeLoginType 是 Login 响应原样 loginType——用户数据接口靠这组字段认人，
    /// 缺了会被当成未登录（v20 之前 iOS 根本没有这组 comm，是每日推荐/我喜欢
    /// 加载不出来的根因之一）。
    static func qqUserDataComm(session: MusicSession) -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 7658,
            "v": 7658,
            "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
            "tmeAppID": "qqmusic",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "uid": session.accountID.isEmpty ? "0" : session.accountID,
        ]
        // 安卓：凭证有效（有 musicid + musickey）时才加 qq / authst / tmeLoginType。
        if !session.accountID.isEmpty, session.accountID != "0",
           let musicKey = qqMusicKey(from: session) {
            comm["qq"] = session.accountID
            comm["authst"] = musicKey
            if let loginType = qqLoginType(from: session) {
                comm["tmeLoginType"] = loginType
            }
        }
        return comm
    }

    /// v21：QQ 用户数据 cgi 请求（安卓 QqDirectMusicClient.cgi 原样）：
    /// POST musicu.fcg 裸 URL（不带 g_tk），body 键名 "<module>.<method>"，
    /// Cookie 用会话凭证整串。
    static func qqCGIRequest(
        module: String, method: String, param: [String: Any], session: MusicSession
    ) throws -> URLRequest {
        let key = "\(module).\(method)"
        let body: [String: Any] = [
            "comm": qqUserDataComm(session: session),
            key: [
                "module": module,
                "method": method,
                "param": param,
            ] as [String: Any],
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw SourceError.notConfigured("无法构造 QQ 用户数据请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let credential = session.credential, !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// 从会话 Cookie 串里取 musickey（qm_keyst 优先，退 qqmusic_key）。
    private static func qqMusicKey(from session: MusicSession) -> String? {
        qqCookieValue("qm_keyst", from: session) ?? qqCookieValue("qqmusic_key", from: session)
    }

    /// comm 的 tmeLoginType：优先会话里存的 Login 响应原样值；
    /// v20 旧会话没存字段，但它的 Cookie 里 login_type 正是原样值，兜底解析。
    private static func qqLoginType(from session: MusicSession) -> Int? {
        if let loginType = session.qqLoginType { return loginType }
        if let raw = qqCookieValue("login_type", from: session) { return Int(raw) }
        return nil
    }

    private static func qqCookieValue(_ name: String, from session: MusicSession) -> String? {
        guard let credential = session.credential, !credential.isEmpty else { return nil }
        for pair in credential.components(separatedBy: ";") {
            let kv = pair.components(separatedBy: "=")
            if kv.count >= 2,
               kv[0].trimmingCharacters(in: .whitespaces) == name {
                let value = kv[1...].joined(separator: "=")
                    .trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// QQ 登录类 musicu.fcg 请求：裸 URL、无 Cookie、Content-Type application/json。
    private static func qqLoginMusicRequest(body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw SourceError.notConfigured("无法构造 QQ 登录请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// 歌词请求。
    /// QQ：实测必须带 `Referer: https://y.qq.com/portal/player.html` 与 g_tk=5381，
    /// 否则返回 retcode -1310；v1 缺这两个，已补。
    /// 网易：中继 ncm/lyric，实测返回结构化歌词 `{"lines":[{"t":毫秒,"txt":"..."}]}`，
    /// 解码见 SourceResponseDecoder.lyricText。
    static func lyricsRequest(song: Song, config: SourceConfiguration) throws -> URLRequest {
        switch song.source {
        case .qq:
            var request = try get(
                base: config.qqLyricURL, path: "",
                query: ["songmid": song.id, "format": "json", "g_tk": "5381"],
                session: nil
            )
            request.setValue(
                "https://y.qq.com/portal/player.html", forHTTPHeaderField: "Referer"
            )
            return request
        case .netease:
            // 已核实：中继 ncm/lyric，实测返回结构化歌词 {"lines":[...]}。
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/lyric",
                query: ["id": song.id],
                session: nil
            )
        }
    }

    /// 推荐请求。
    /// 网易：中继 `ncm/personalized/newsong`，实测免登录可用，返回 `{"result":[{"song":{...}}]}`。
    /// 每日推荐（`ncm/recommend/songs`）与歌单推荐（`ncm/recommend/resource`）实测需登录，
    /// 未登录时用新歌推荐兜底，不另外弹错。
    /// QQ：v21 起已登录走 qqUserSections（RecommendFeed + DissInfo，安卓同款），
    /// 不经本方法；未登录时仍抛错走 RecommendationsService 的本地快捷搜索兜底。
    static func recommendationsRequest(
        source: MusicSource, config: SourceConfiguration
    ) throws -> URLRequest {
        switch source {
        case .qq:
            throw SourceError.notConfigured("QQ 推荐端点未核实，走本地兜底")
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/personalized/newsong",
                query: [:], session: nil
            )
        }
    }

    private static func get(
        base: URL, path: String,
        query: [String: String],
        session: MusicSession?
    ) throws -> URLRequest {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        // v14：QQ 基址 https://c.y.qq.com 没有路径，basePath 为 ""，appendingPathComponent
        // 得 "soso/fcgi-bin/client_search_cp"（无前导 "/"），URLComponents.url 为 nil →
        // 抛“无法构造请求地址”。网易中继基址带路径 /cm 所以没事。带 host 的 URL 路径
        // 必须以 "/" 开头，拼好后统一补齐（空路径时补成 "/"）。
        var joined = path.isEmpty ? basePath : (basePath as NSString)
            .appendingPathComponent(path)
        if !joined.hasPrefix("/") { joined = "/" + joined }
        components?.path = joined
        components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else {
            throw SourceError.notConfigured("无法构造请求地址：\(base)/\(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 与安卓侧下载 fetch 一致：只带 Accept-Encoding: identity。
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let credential = session?.credential, !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "Cookie")
        }
        return request
    }
}

/// QQ 请求用的设备标识与请求头（按安卓 QqDirectMusicClient 原样复现）。
/// QIMEI / 机型 / ROM 串都是 smali 里的固定值（安卓侧本身就是伪造的固定设备指纹）。
enum QQDevice {
    /// QQ 安卓客户端 UA（smali 核实）。
    static let userAgent = "QQMusic 2005000982(android 15) (Phone)"

    /// 32 位 hex 随机 guid（QqDirectMusicClient.randomGuid：abcdef0123456789 字符集）。
    static func randomGUID() -> String {
        let hex = "abcdef0123456789"
        return String((0..<32).map { _ in hex.randomElement() ?? "a" })
    }

    /// musicu.fcg 的 comm 对象（安卓侧固定设备指纹 + uin）。
    static func comm(uin: String) -> [String: Any] {
        [
            "ct": 24,
            "cv": "0",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "notice": 0,
            "platform": "yqq.json",
            "needNewCode": 1,
            "uin": uin,
            "chid": "10003505",
            "QIMEI": "abcdef1234567890abcdef1234567890",
            "OpenUDID": randomGUID(),
            "os_ver": "15",
            "phonetype": "MI 6",
            "devicelevel": "29",
            "newdevicelevel": "29",
            "rom": "xiaomi/iarim/sagit:10/eomam.200122.001/7654321:user/release-keys",
        ]
    }
}

/// 搜索 / 推荐响应的 JSON 解码。解码容错：字段缺失时跳过该项，不整体失败。
enum SearchResponseDecoder {

    static func songs(from data: Data, source: MusicSource) throws -> [Song] {
        let json = try JSONSerialization.jsonObject(with: data)
        // 尽量从多种常见结构里找歌曲数组；找不到返回空数组（不抛错，
        // 搜索无结果与解析失败要区分：解析失败由调用方按 invalidResponse 处理）。
        let items = extractSongDicts(from: json)
        return items.compactMap { Song(from: $0, source: source) }
    }

    static func recommendationSections(from data: Data, source: MusicSource) throws -> [RecommendationSection] {
        let json = try JSONSerialization.jsonObject(with: data)
        let items = extractSongDicts(from: json)
        let songs = items.compactMap { Song(from: $0, source: source) }
        guard !songs.isEmpty else { return [] }
        return [RecommendationSection(title: "推荐歌曲", items: songs.map { RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil) })]
    }

    private static func extractSongDicts(from json: Any) -> [[String: Any]] {
        // data / list / songs / result.songs 等多种包法都试一遍。
        if let dict = json as? [String: Any] {
            for key in ["data", "list", "songs", "result"] {
                if let arr = dict[key] as? [[String: Any]] {
                    // 新歌推荐的包法：result 是 [{"song": {...}}, ...]。
                    if arr.first?["song"] is [String: Any] {
                        return arr.compactMap { $0["song"] as? [String: Any] }
                    }
                    return arr
                }
                if let inner = dict[key] as? [String: Any],
                   let arr = inner["songs"] as? [[String: Any]] { return arr }
            }
            if let arr = dict["data"] as? [String: Any],
               let songs = arr["song"] as? [String: Any],
               let list = songs["list"] as? [[String: Any]] { return list }
        }
        if let arr = json as? [[String: Any]] { return arr }
        return []
    }
}

/// 取播放地址响应的解码：从响应里找出可用 URL；找不到返回 nil（调用方抛 noURLReturned）。
enum SourceResponseDecoder {

    static func audioSource(
        from data: Data, song: Song, quality: AudioQuality, allowDolby: Bool
    ) throws -> AudioSource? {
        let json = try JSONSerialization.jsonObject(with: data)
        guard var urlString = extractURL(from: json) else {
            return nil
        }
        // v22（共享播放层）：Info.plist 无 ATS 例外，http 明文地址会被
        // AVPlayer 静默拦截（item 直接 .failed）——网易 CDN（music.126.net）
        // 默认下发的就是 http 地址，取到址也播不了；QQ sip 同理可为 http。
        // 两家 CDN 都支持 https，统一在解码出口升 https，一处覆盖两边。
        if urlString.hasPrefix("http://") {
            urlString = "https://" + String(urlString.dropFirst("http://".count))
        }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        let dict = json as? [String: Any]
        let dataDict = (dict?["data"] as? [String: Any])
            ?? (dict?["data"] as? [[String: Any]])?.first
        return AudioSource(
            url: url,
            md5: dataDict?["md5"] as? String,
            format: dataDict?["type"] as? String ?? dataDict?["format"] as? String,
            quality: quality,
            isDolby: allowDolby,
            isFromCache: false,
            cacheKey: nil
        )
    }

    /// 歌词文本提取：QQ 返回 JSON（lyric 字段为 base64），网易返回纯 LRC 文本或 JSON。
    static func lyricText(from data: Data, source: MusicSource) -> String? {
        if let text = String(data: data, encoding: .utf8),
           text.contains("[00:") || text.contains("[01:") {
            return text
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let dict = json as? [String: Any] else { return nil }
        // 网易中继的结构化歌词：{"lines": [{"t": 毫秒, "txt": "..."}]} → 转成 LRC。
        if let lines = dict["lines"] as? [[String: Any]], !lines.isEmpty {
            let lrcLines = lines.compactMap { line -> String? in
                guard let ms = line["t"] as? TimeInterval,
                      let txt = line["txt"] as? String else { return nil }
                let totalSeconds = ms / 1000
                let minutes = Int(totalSeconds / 60)
                let seconds = totalSeconds - Double(minutes * 60)
                return String(format: "[%02d:%05.2f]%@", minutes, seconds, txt)
            }
            guard !lrcLines.isEmpty else { return nil }
            return lrcLines.joined(separator: "\n")
        }
        for key in ["lyric", "lrc", "data"] {
            if let value = dict[key] as? String {
                if let decoded = Data(base64Encoded: value),
                   let text = String(data: decoded, encoding: .utf8) {
                    return text
                }
                return value
            }
            if let inner = dict[key] as? [String: Any],
               let value = inner["lyric"] as? String {
                if let decoded = Data(base64Encoded: value),
                   let text = String(data: decoded, encoding: .utf8) {
                    return text
                }
                return value
            }
        }
        return nil
    }

    private static func extractURL(from json: Any) -> String? {
        // 1. 顶层 url
        if let dict = json as? [String: Any] {
            if let url = dict["url"] as? String, !url.isEmpty { return url }
            // 2. data.url / data[0].url（网易 player/url 的包法）
            if let dataDict = dict["data"] as? [String: Any],
               let url = dataDict["url"] as? String, !url.isEmpty { return url }
            if let dataArray = dict["data"] as? [[String: Any]],
               let url = dataArray.first?["url"] as? String, !url.isEmpty { return url }
            // 3. QQ vkey 的包法：req.data.sip + midurlinfo[0].purl。
            // v22：键名与安卓同款 "music.vkey.GetVkey.UrlGetVkey"（兼容旧 req_0）；
            // purl 为空时按安卓顺序退 wifiurl / flowurl；sip 优先取 https 条目，
            // 拼出的地址若是 http 升 https（Info.plist 无 ATS 例外，http 会被
            // AVPlayer 静默拦截）。
            let req = (dict["music.vkey.GetVkey.UrlGetVkey"] as? [String: Any])
                ?? (dict["req_0"] as? [String: Any])
            if let reqData = req?["data"] as? [String: Any],
               let sips = reqData["sip"] as? [String],
               let sip = sips.first(where: { $0.hasPrefix("https://") }) ?? sips.first,
               let midurlinfo = reqData["midurlinfo"] as? [[String: Any]],
               let firstInfo = midurlinfo.first {
                for key in ["purl", "wifiurl", "flowurl"] {
                    if let part = firstInfo[key] as? String, !part.isEmpty {
                        var full = sip + part
                        if full.hasPrefix("http://") {
                            full = "https://" + String(full.dropFirst("http://".count))
                        }
                        return full
                    }
                }
            }
        }
        return nil
    }
}

private extension Song {
    /// 从搜索响应的字典构造 Song。字段名按两家上游常见写法容错匹配。
    init?(from dict: [String: Any], source: MusicSource) {
        let id: String?
        if let value = dict["songmid"] as? String { id = value }
        else if let value = dict["id"] as? Int { id = String(value) }
        else if let value = dict["id"] as? String { id = value }
        else if let value = dict["songid"] as? String { id = value }
        else { id = nil }
        guard let id, !id.isEmpty else { return nil }

        let title = (dict["songname"] as? String)
            ?? (dict["name"] as? String)
            ?? (dict["title"] as? String)
            ?? ""
        guard !title.isEmpty else { return nil }

        var artist = ""
        if let value = dict["singer"] as? String { artist = value }
        else if let singers = dict["singer"] as? [[String: Any]] {
            artist = singers.compactMap { $0["name"] as? String }.joined(separator: " / ")
        } else if let artists = dict["artists"] as? [[String: Any]] {
            artist = artists.compactMap { $0["name"] as? String }.joined(separator: " / ")
        } else if let ar = dict["ar"] as? [[String: Any]] {
            // 网易 cloudsearch / 新歌推荐：ar: [{name}]。
            artist = ar.compactMap { $0["name"] as? String }.joined(separator: " / ")
        } else if let value = dict["artist"] as? String { artist = value }

        let album = (dict["albumname"] as? String)
            ?? (dict["album"] as? [String: Any])?["name"] as? String
            ?? (dict["al"] as? [String: Any])?["name"] as? String
        let duration = (dict["interval"] as? TimeInterval)
            ?? (dict["duration"] as? TimeInterval).map { $0 / 1000 }
            ?? (dict["dt"] as? TimeInterval).map { $0 / 1000 }
            ?? 0
        var coverURL: URL?
        if let value = dict["cover"] as? String { coverURL = URL(string: value) }
        else if let value = dict["albumpic"] as? String { coverURL = URL(string: value) }
        else if let value = dict["albummid"] as? String, !value.isEmpty {
            // v21：QQ 歌曲（含 DissInfo 歌单条目）封面按 albummid 拼 y.qq.com
            // 图片地址（安卓同款 T002R300x300M000 前缀）。
            coverURL = URL(string: "https://y.qq.com/music/photo_new/T002R300x300M000\(value).jpg")
        }
        else if let value = (dict["al"] as? [String: Any])?["picUrl"] as? String {
            coverURL = URL(string: value)
        }

        // QQ 的 mediaMid（取播放地址的文件名用；网易没有）。
        let mediaMid = (dict["media_mid"] as? String)
            ?? (dict["strMediaMid"] as? String)

        self.init(
            id: id, title: title, artist: artist, album: album,
            source: source, duration: duration, coverURL: coverURL,
            mediaMid: mediaMid
        )
    }
}
