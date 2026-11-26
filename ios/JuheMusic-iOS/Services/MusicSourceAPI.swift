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
        neteaseRelayBaseURL: URL(string: "https://api.bileizhen.top/api/netease")!,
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
    func recommendations(source: MusicSource) async throws -> [RecommendationSection]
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
        // QQ：QqMusicRepository.source(song, AUTO) 只有一个候选 "auto"，
        // 调 song/url（level=auto）。网易：ncm/song/url，level=auto。
        // allowDolby 对应安卓侧的 supportsDolby：AUTO/DOLBY 时播放侧为 true，
        // 下载侧此前恒 false 是 v2 之前下载失败的原因之一；iOS 侧与播放侧一致。
        let request = try SourceEndpoints.resolveRequest(
            song: song, quality: quality, allowDolby: allowDolby,
            session: session, config: config
        )
        let data = try await perform(request)
        guard let audio = try SourceResponseDecoder.audioSource(
            from: data, song: song, quality: quality, allowDolby: allowDolby
        ) else {
            // 响应里没有可用地址：对标安卓 url 为空抛出的无 message 异常。
            throw SourceError.noURLReturned
        }
        return audio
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

    func recommendations(source: MusicSource) async throws -> [RecommendationSection] {
        let request = try SourceEndpoints.recommendationsRequest(source: source, config: config)
        let data = try await perform(request)
        return try SearchResponseDecoder.recommendationSections(from: data, source: source)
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

    /// 搜索请求。路径待核对（见 README 清单），只改这里。
    static func searchRequest(
        keyword: String, source: MusicSource, config: SourceConfiguration
    ) throws -> URLRequest {
        switch source {
        case .qq:
            // 待核对：QQ 搜索路径与参数名。
            return try get(
                base: config.qqBaseURL, path: "soso/fcgi-bin/client_search_cp",
                query: ["w": keyword, "format": "json"],
                session: nil
            )
        case .netease:
            // 待核对：网易搜索路径与参数名。
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/search",
                query: ["keywords": keyword],
                session: nil
            )
        }
    }

    /// 取播放地址请求。路径已核实（smali）：QQ `song/url`、网易 `ncm/song/url`。
    /// `level` 参数已核实（REPORT.md：QQ 单候选 "auto"，网易 level=auto）。
    static func resolveRequest(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?,
        config: SourceConfiguration
    ) throws -> URLRequest {
        switch song.source {
        case .qq:
            // QqMusicRepository.resolveSource 调 song/url；v1 变体为 song/url/v1。
            // songmid 为 QQ 歌曲唯一标识（与 Song.id 对应）。
            return try get(
                base: config.qqBaseURL, path: "song/url",
                query: [
                    "songmid": song.id,
                    "level": quality.rawValue,
                    "dolby": allowDolby ? "1" : "0",
                ],
                session: session
            )
        case .netease:
            // NeteaseGateway 按 ncm/song/url 前缀分流到中继。
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/song/url",
                query: [
                    "id": song.id,
                    "level": quality.rawValue,
                    "dolby": allowDolby ? "1" : "0",
                ],
                session: session
            )
        }
    }

    /// 歌词请求。QQ 歌词地址已核实（smali 里的完整 URL）。
    static func lyricsRequest(song: Song, config: SourceConfiguration) throws -> URLRequest {
        switch song.source {
        case .qq:
            return try get(
                base: config.qqLyricURL, path: "",
                query: ["songmid": song.id, "format": "json"],
                session: nil
            )
        case .netease:
            // 待核对：网易歌词路径。
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/lyric",
                query: ["id": song.id],
                session: nil
            )
        }
    }

    /// 推荐请求。路径待核对（见 README 清单），只改这里。
    static func recommendationsRequest(
        source: MusicSource, config: SourceConfiguration
    ) throws -> URLRequest {
        switch source {
        case .qq:
            return try get(
                base: config.qqBaseURL, path: "song/recommend",
                query: [:], session: nil
            )
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/recommend",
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
        let joined = path.isEmpty ? basePath : (basePath as NSString)
            .appendingPathComponent(path)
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
                if let arr = dict[key] as? [[String: Any]] { return arr }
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
        guard let urlString = extractURL(from: json),
              let url = URL(string: urlString),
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
            // 3. QQ song/url 的包法：req_0.data.sip + midurlinfo[0].purl
            if let req = dict["req_0"] as? [String: Any],
               let reqData = req["data"] as? [String: Any],
               let sip = (reqData["sip"] as? [String])?.first,
               let midurlinfo = reqData["midurlinfo"] as? [[String: Any]],
               let purl = midurlinfo.first?["purl"] as? String, !purl.isEmpty {
                return sip + purl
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
        } else if let value = dict["artist"] as? String { artist = value }

        let album = (dict["albumname"] as? String)
            ?? (dict["album"] as? [String: Any])?["name"] as? String
        let duration = (dict["interval"] as? TimeInterval)
            ?? (dict["duration"] as? TimeInterval).map { $0 / 1000 }
            ?? 0
        var coverURL: URL?
        if let value = dict["cover"] as? String { coverURL = URL(string: value) }
        else if let value = dict["albumpic"] as? String { coverURL = URL(string: value) }

        self.init(
            id: id, title: title, artist: artist, album: album,
            source: source, duration: duration, coverURL: coverURL
        )
    }
}
