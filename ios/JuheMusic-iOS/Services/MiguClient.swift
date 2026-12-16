import Foundation

/// v147：咪咕音乐。协议事实来自公开开源仓
/// （musicfree-migu / MiguWave / Domdkw / TuneWeave，
/// 只看事实独立实现）。匿名搜索/取址/歌词；登录走
/// 官方页 pacmtoken（WebView 官方登录后换 token，
/// 不碰账号密码）；收藏端点形状待真机样本核对，
/// 探针记形状。试听片段照播（放开试听），会员专属
/// 不绕付费墙。
enum MiguError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

final class MiguClient {
    static let shared = MiguClient()
    private init() {}

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var lyricURLCache: [String: String] = [:]
    /// v154：定性版权下架短时记忆（key=歌 id+版权 id+
    /// 内容 id+登录有无，值=判死时刻，TTL 5 分钟）。
    /// 只存「多程一致 440000+版权文案」的定性结论：
    /// 外层 AudioSourceResolver 对咪咕仍按音质/Dolby
    /// 多轮重试取址（不在本文件），无记忆时一首版权
    /// 歌要把全部候选程重走数轮才抛错、拖慢跳歌与
    /// 跨平台救援；有记忆后重试轮次立即同文案抛错。
    /// 登录状态变化 key 即变，不误杀重登后的重试。
    private var copyrightDeadCache: [String: Date] = [:]
    private var fingerprintCache: (value: String, at: Date)?

    // MARK: - 探针 mg-

    private(set) var lastAuthProbe: String {
        get { defaults.string(forKey: "juhe.mg.probe.auth") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.mg.probe.auth") }
    }
    private(set) var lastLikedProbe: String {
        get { defaults.string(forKey: "juhe.mg.probe.liked") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.mg.probe.liked") }
    }
    private(set) var lastLoginProbe: String {
        get { defaults.string(forKey: "juhe.mg.probe.login") ?? "" }
        set { defaults.set(newValue, forKey: "juhe.mg.probe.login") }
    }

    private func stamp(_ prefix: String, _ event: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return "\(prefix) \(formatter.string(from: Date())) \(event)"
    }

    private func chain(
        _ current: String, _ segment: String,
        limit: Int = 480
    ) -> String {
        var merged = current.isEmpty
            ? segment : current + " → " + segment
        while merged.count > limit {
            var segments = merged.components(separatedBy: " → ")
            guard segments.count > 1 else { break }
            segments.removeFirst()
            merged = segments.joined(separator: " → ")
        }
        return merged
    }

    func noteAuthProbe(_ event: String) {
        // v152：取址多程探针一轮可达 7 程，链长放宽到
        // 与收藏同级，防首程被截断看不到 440000 出处。
        lastAuthProbe = chain(
            lastAuthProbe, stamp("mg-auth", event),
            limit: 1600)
    }
    func noteLikedProbe(_ event: String) {
        // v151：收藏多程兜底，探针改链式（同 mg-auth），
        // likedSongs 起手清链，一轮全程形状可回读。
        lastLikedProbe = chain(
            lastLikedProbe, stamp("mg-liked", event),
            limit: 1600)
    }
    func noteLoginProbe(_ event: String) {
        lastLoginProbe = chain(lastLoginProbe, stamp("mg-login", event))
    }
    func noteSyncSlotProbe(_ event: String) {
        noteLikedProbe(event)
        noteAuthProbe(event)
    }

    private(set) var expiredFlag: Bool {
        get { defaults.bool(forKey: "juhe.mg.expired") }
        set { defaults.set(newValue, forKey: "juhe.mg.expired") }
    }
    func clearExpiredFlag() { expiredFlag = false }

    // MARK: - 传输

    /// v152：请求头两套。current=iOS 现行（收藏/搜索
    /// 已实证通，不动）；android=安卓 MiguApi.headers
    /// 口径（桌面 UA/Referer /v5//Accept/test=00，
    /// 出处 apk-work juhe-phone MiguApi.java，协议事实
    /// 源 horizon0514/MiguWave），只作取址候选程，
    /// 隔离验证 440000 是否头组差异所致。
    enum HeaderStyle { case current, android }

    private static func baseHeaders(
        token: String?, style: HeaderStyle = .current
    ) -> [String: String] {
        if style == .android {
            var headers: [String: String] = [
                "channel": "014X031", "subchannel": "014X031",
                "platform": "H5", "version": "6.8.8",
                "ua": "Android_migu", "appId": "1101000001",
                "test": "00",
                "Referer": "https://music.migu.cn/v5/",
                "Origin": "https://music.migu.cn",
                "Accept": "application/json, text/plain, */*",
                "Accept-Language": "zh-CN,zh;q=0.9",
                "User-Agent": "Mozilla/5.0 (Macintosh; "
                    + "Intel Mac OS X 10_15_7) "
                    + "AppleWebKit/537.36 (KHTML, like Gecko) "
                    + "Chrome/125.0 Safari/537.36",
            ]
            if let token, !token.isEmpty {
                headers["pacmtoken"] = token
                headers["Cookie"] = "pacmtoken=\(token)"
            }
            return headers
        }
        var headers: [String: String] = [
            "channel": "014X031", "subchannel": "014X031",
            "platform": "H5", "version": "6.8.8",
            "ua": "Android_migu", "appId": "1101000001",
            "Referer": "https://music.migu.cn/",
            "Origin": "https://music.migu.cn",
            "User-Agent": "Mozilla/5.0 (Linux; Android 13) "
                + "AppleWebKit/537.36 Chrome/120.0.0.0 "
                + "Mobile Safari/537.36",
        ]
        if let token, !token.isEmpty {
            headers["pacmtoken"] = token
            headers["Cookie"] = "pacmtoken=\(token)"
        }
        return headers
    }

    /// 回 (data, http, 响应头 pacmtoken 轮换值)。
    private func rawRequest(
        method: String, url: URL, token: String?,
        body: Data? = nil, contentType: String? = nil,
        style: HeaderStyle = .current
    ) async throws -> (Data, HTTPURLResponse?) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in Self.baseHeaders(
            token: token, style: style) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            let http = response as? HTTPURLResponse
            // pacmtoken 轮换：响应头 / Set-Cookie 回存。
            if let http {
                var rotated = http.value(
                    forHTTPHeaderField: "pacmtoken") ?? ""
                if rotated.isEmpty,
                   let cookie = http.value(
                       forHTTPHeaderField: "Set-Cookie") {
                    for part in cookie.components(separatedBy: ";") {
                        let trimmed = part.trimmingCharacters(
                            in: .whitespaces)
                        if trimmed.hasPrefix("pacmtoken=") {
                            rotated = String(
                                trimmed.dropFirst("pacmtoken=".count))
                        }
                    }
                }
                // v152：同值不写再加一层——与已存值相同
                // 也不落盘（调用方 token 可能已过期一版，
                // 并行请求轮换回同一新值时防重复写会话；
                // 刷新循环本身归子任务 A，此处只节流）。
                if !rotated.isEmpty, rotated != token,
                   var session = SessionStore.shared
                       .session(for: .migu),
                   session.credential != rotated {
                    session.credential = rotated
                    SessionStore.shared.save(session)
                    noteAuthProbe("token rotated")
                }
            }
            return (data, http)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw MiguError.message(
                "咪咕请求失败：\(error.localizedDescription)")
        }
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

    static func obj(
        _ dict: [String: Any]?, _ key: String
    ) -> [String: Any] {
        (dict?[key] as? [String: Any]) ?? [:]
    }

    private func jsonRequest(
        method: String, url: URL, token: String?,
        body: Data? = nil, contentType: String? = nil,
        style: HeaderStyle = .current
    ) async throws -> [String: Any] {
        let (data, _) = try await rawRequest(
            method: method, url: url, token: token,
            body: body, contentType: contentType,
            style: style)
        guard let json = (try? JSONSerialization.jsonObject(
            with: data)) as? [String: Any] else {
            throw MiguError.message(
                "咪咕响应不可解析（len=\(data.count)）")
        }
        let code = Self.str(json, "code")
        if code == "290001" {
            expiredFlag = true
            noteAuthProbe("session expired code=290001")
        }
        return json
    }

    // MARK: - 歌曲解析

    /// v152 封面提取（只认有出处的形状，探针记命中键）：
    /// 扁平 img3/img2/img1/cover（安卓 MiguApi.trackToSong
    /// + music-lib MiguSongItem）；img（mxget ImgItem.img）；
    /// 嵌套数组 imgItems[]/albumImgs[]/imgs[] 的 .img
    /// （music-lib/mxget 歌单与搜索形状，收藏 my-song
    /// 疑似此形——v151 收藏 50 首全无封面而扁平键已认，
    /// 说明封面不在扁平位）；imgItem.img（mxget 歌单）；
    /// largePic/mediumPic/smallPic（mxget SongPicResponse
    /// 字段族）；末档 albumPic/picUrl/pic_url/imgurl/
    /// albumImg/singerPic 为同族别名兜底（命中键进探针，
    /// 真机若只命中别名即知形状，歌手图仅最后兜底）。
    /// 归一照安卓 img()：//→https:、/相对→
    /// d.musicapp.migu.cn（歌单封面 /data/oss/... 相对
    /// 路径事实见 mireo-5in1-source 说明）、http→https；
    /// 裸域名路径补 https://。尺寸参数不改写（无实证
    /// 规则，改写可能 404）。
    static func coverInfo(
        _ item: [String: Any]
    ) -> (url: URL?, key: String) {
        func normalize(_ raw: String) -> URL? {
            var text = raw.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if text.hasPrefix("//") {
                text = "https:" + text
            } else if text.hasPrefix("/") {
                text = "https://d.musicapp.migu.cn" + text
            } else if text.lowercased().hasPrefix("http://") {
                text = "https://" + text.dropFirst(7)
            } else if !text.lowercased().hasPrefix("https://") {
                // 裸 host/path 形态才补协议，纯文件名不猜。
                guard text.contains("."),
                      text.contains("/") else { return nil }
                text = "https://" + text
            }
            guard let url = URL(string: text),
                  let host = url.host, !host.isEmpty
            else { return nil }
            return url
        }
        for key in ["img3", "img2", "img1", "img", "cover",
                    "largePic", "mediumPic", "smallPic"] {
            if let url = normalize(str(item, key)) {
                return (url, key)
            }
        }
        for key in ["imgItems", "albumImgs", "imgs"] {
            guard let array = item[key] as? [[String: Any]]
            else { continue }
            // 多尺寸时取 imgSizeType 数值最大者（无数值
            // 取最后一个非空，尺寸序通常升序）。
            var best: (score: Int, url: URL)?
            for (index, entry) in array.enumerated() {
                guard let url = normalize(str(entry, "img"))
                else { continue }
                let size = Int(str(entry, "imgSizeType")) ?? 0
                let score = size > 0 ? size * 1000 + index : index
                if best == nil || score >= best!.score {
                    best = (score, url)
                }
            }
            if let best { return (best.url, key + "[].img") }
        }
        if let imgItem = item["imgItem"] as? [String: Any],
           let url = normalize(str(imgItem, "img")) {
            return (url, "imgItem.img")
        }
        for key in ["albumPic", "picUrl", "pic_url",
                    "imgurl", "albumImg", "singerPic"] {
            if let url = normalize(str(item, key)) {
                return (url, key)
            }
        }
        return (nil, "")
    }

    /// 封面命中探针片段：cover=n/total keys=[键:数]，
    /// 只键名不记 URL。
    static func coverProbe(
        _ pairs: [(song: Song, key: String)]
    ) -> String {
        var counts: [String: Int] = [:]
        var hit = 0
        for pair in pairs where pair.song.coverURL != nil {
            hit += 1
            counts[pair.key.isEmpty ? "?" : pair.key,
                   default: 0] += 1
        }
        let keys = counts.keys.sorted()
            .map { "\($0):\(counts[$0] ?? 0)" }
            .joined(separator: ",")
        return "cover=\(hit)/\(pairs.count)"
            + (keys.isEmpty ? "" : " keys=[\(keys)]")
    }

    static func parseSong(_ item: [String: Any]) -> Song? {
        parseSongWithCover(item)?.song
    }

    static func parseSongWithCover(
        _ item: [String: Any]
    ) -> (song: Song, key: String)? {
        // v151 真值表（别名只放宽、不放松守卫）：
        // content/copyright/title 三者任一别名命中且非空
        //   → 成歌；任一全空 → nil（搜索口径不变）。
        // 歌单旧形状（musicListContent contentList 等）
        // 字段名与搜索形状可能不同，故补别名。
        func firstStr(_ keys: [String]) -> String {
            for key in keys {
                let value = str(item, key)
                if !value.isEmpty { return value }
            }
            return ""
        }
        let contentID = firstStr(["contentId", "contentID"])
        let copyrightID = firstStr(["copyrightId", "copyrightID"])
        let title = firstStr(
            ["songName", "name", "title", "songTitle"])
        guard !contentID.isEmpty, !copyrightID.isEmpty,
              !title.isEmpty else { return nil }
        var artist = ""
        if let singers = item["singerList"] as? [[String: Any]] {
            artist = singers
                .map {
                    let name = str($0, "name")
                    return name.isEmpty
                        ? str($0, "singerName") : name
                }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
        }
        if artist.isEmpty,
           let singers = item["singers"] as? [String] {
            artist = singers
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
        }
        if artist.isEmpty {
            artist = firstStr(["singerName", "artist", "singer"])
        }
        var album = firstStr(["album", "albumName"])
        if album.isEmpty,
           let albums = item["albums"] as? [[String: Any]] {
            // music-lib 形状 albums[].name。
            album = albums.map { str($0, "name") }
                .first { !$0.isEmpty } ?? ""
        }
        let duration = Double(
            firstStr(["duration", "length"])) ?? 0
        let cover = coverInfo(item)
        var song = Song(
            id: contentID, title: title,
            artist: artist.isEmpty ? "未知歌手" : artist,
            album: album.isEmpty ? nil : album,
            source: .migu, duration: duration,
            coverURL: cover.url)
        song.miguContentId = contentID
        song.miguCopyrightId = copyrightID
        // v148：条目若带收藏时间字段取真值（无则 nil，
        // 组装层首次见面打戳兜底）。
        let favoriteTime = Song.extractFavoriteTime(from: [item])
        if favoriteTime > 0 { song.favoriteTime = favoriteTime }
        return (song, cover.key)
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
            // v151：补歌单形状键（contentList 为开源
            // musicListContent 事实形状，余为同族候选）；
            // 原键序在前，搜索命中路径不变。
            for key in ["contents", "list", "songs", "items",
                        "data", "result", "contentList",
                        "songList", "musicList", "songItems",
                        "records", "rows"] {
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

    // MARK: - 搜索（匿名）

    func search(keyword: String) async throws -> [Song] {
        try await searchPage(keyword: keyword, page: 1)
    }

    func searchAll(keyword: String) async throws -> [Song] {
        var collected: [Song] = []
        var seen = Set<String>()
        for page in 1...10 {
            let songs = try await searchPage(
                keyword: keyword, page: page)
            var added = 0
            for song in songs where !seen.contains(song.id) {
                seen.insert(song.id)
                collected.append(song)
                added += 1
            }
            // v152：服务端可能封顶每页回数（收藏实证
            // pageSize=100 只回 50），终止只认无新增，
            // 不认回数<请求数，防同病截断搜索。
            if added == 0 { break }
        }
        return collected
    }

    private func searchPage(
        keyword: String, page: Int
    ) async throws -> [Song] {
        guard let url = Self.makeURL(
            "https://app.u.nf.migu.cn/pc/resource/song/item/search/v1.0",
            query: [
                ("text", keyword), ("pageNo", String(page)),
                ("pageSize", "20"),
            ]) else { throw MiguError.message("咪咕搜索地址无效") }
        let token = SessionStore.shared
            .session(for: .migu)?.credential
        let (data, _) = try await rawRequest(
            method: "GET", url: url, token: token)
        let parsed = try? JSONSerialization.jsonObject(with: data)
        var items: [[String: Any]] = []
        if let array = parsed as? [[String: Any]] {
            items = array
        } else if let dict = parsed as? [String: Any] {
            let code = Self.str(dict, "code")
            if !code.isEmpty, code != "000000" {
                noteAuthProbe("search fail code=\(code)")
                throw MiguError.message(
                    "咪咕搜索失败（错误码 \(code)）")
            }
            items = Self.deepSongItems(dict)
        }
        var pairs: [(song: Song, key: String)] = []
        var seen = Set<String>()
        for item in items {
            guard let parsed = Self.parseSongWithCover(item),
                  !seen.contains(parsed.song.id) else { continue }
            seen.insert(parsed.song.id)
            pairs.append(parsed)
        }
        noteAuthProbe(
            "search ok count=\(pairs.count) "
            + Self.coverProbe(pairs))
        return pairs.map { $0.song }
    }

    // MARK: - 取址 / 歌词

    /// v152 取址候选程。v151 实证：pc listen HQ/PQ
    /// 均 code=440000 cannot=（顶层 code 拒绝、非
    /// cannotCode 会员码），安卓同端点同参数
    /// （MiguApi.fetchListen：PQ→HQ、resourceType 取
    /// 搜索行值缺省 2、netType=01、scene 空）与 iOS
    /// 差异只在头组（桌面 UA/Referer /v5//Accept/
    /// test=00）与音质序。故候选程逐个隔离变量：
    /// pc 现行头 → android 头组 → 匿名（去 token，
    /// 免费/试听放行）→ 旧 listen-url 端点
    /// （MIGUM2.0/v2.0/content/listen-url，mxget/
    /// music-get 协议事实，带真实 copyrightId，
    /// 不用 copyrightId=0 绕墙）→ LQ 低档。
    /// 任一程出 url 即播（含试听片段）；全程无 url
    /// 按 dialog/code 分类给明确文案（见 resolvePlayURL
    /// 尾部真值表），会员专属不绕墙。每程探针
    /// route/tone/code/cannot/url/dialog 摘要（截 30
    /// 字）+ ref 分类，只记事件/码，不记 token。
    /// v153 真机实证：部分歌各程 code=440000、
    /// dialog=「应版权方要求，该内容已经无法提供」
    /// url=0（pc/android/anon/listen-url 全同），
    /// LQ code=444001 资源类型错误——版权下架是
    /// 内容级真不能播，不是登录/会员问题，文案与
    /// 判死都按此分清，不误报登录过期。
    private struct ListenRoute {
        let name: String
        let base: String
        let token: String?
        let tone: String
        let style: HeaderStyle
    }

    private func listen(
        song: Song, route: ListenRoute
    ) async throws -> [String: Any] {
        guard let url = Self.makeURL(route.base, query: [
            ("resourceType", "2"),
            ("copyrightId", song.miguCopyrightId ?? ""),
            ("contentId", song.miguContentId ?? song.id),
            ("toneFlag", route.tone), ("netType", "01"),
            ("scene", ""),
        ]) else { throw MiguError.message("咪咕取址地址无效") }
        return try await jsonRequest(
            method: "GET", url: url, token: route.token,
            style: route.style)
    }

    /// v154 单程拒绝分类（探针 ref= 与全灭文案共用）。
    /// 真值表（按序首命中）：
    /// code=440000 且 dialog 含「版权」+无法提供/
    ///   下架/无法播放/不能播放 → copyright（定性
    ///   版权下架，唯一可提前判死/入记忆类；v153
    ///   实证文案「应版权方要求，该内容已经无法
    ///   提供」命中；纯提版权无下架语义不判死）；
    /// dialog 含「版权」+无法提供/下架/无法播放
    ///   但 code 非 440000 → copyrightDialog
    ///   （文案同版权下架，不判死、不入记忆；
    ///   纯提版权无下架语义不算，防会员文案误判）；
    /// dialog 含「下架/无法提供」→ removed；
    /// code=290001 或 dialog 登录失效/过期/重新登录
    ///   → expired；cannotCode 会员码或 dialog
    ///   会员/白金/畅听 → vip；dialog 请/需要登录
    ///   → login；code=444001 或 dialog 资源类型
    ///   → resource（音质档位级，LQ 实证，不判歌死）；
    /// code=440000 无文案 → refused；其余 → other。
    private enum RefusalKind: String {
        case copyright, copyrightDialog = "copyright-dialog"
        case removed, expired, vip, login, resource
        case refused, other, network, parse
    }

    private static func refusalKind(
        code: String, cannotCode: String, dialog: String
    ) -> RefusalKind {
        let copyrightRemoved = dialog.contains("版权")
            && (dialog.contains("无法提供")
                || dialog.contains("下架")
                || dialog.contains("无法播放")
                || dialog.contains("不能播放"))
        if code == "440000", copyrightRemoved {
            return .copyright
        }
        if copyrightRemoved { return .copyrightDialog }
        if dialog.contains("下架")
            || dialog.contains("无法提供") {
            return .removed
        }
        if code == "290001"
            || dialog.contains("登录已失效")
            || dialog.contains("登录失效")
            || dialog.contains("登录过期")
            || dialog.contains("重新登录") {
            return .expired
        }
        if ["440013", "440022", "440014"].contains(cannotCode)
            || dialog.contains("会员")
            || dialog.contains("白金")
            || dialog.contains("畅听") {
            return .vip
        }
        if dialog.contains("请登录")
            || dialog.contains("需要登录")
            || dialog.contains("未登录") {
            return .login
        }
        if code == "444001"
            || dialog.contains("资源类型") {
            return .resource
        }
        if code == "440000" { return .refused }
        return .other
    }

    private func copyrightDeadKey(
        song: Song, token: String?
    ) -> String {
        "\(song.id)|\(song.miguCopyrightId ?? "")"
            + "|\(song.miguContentId ?? "")"
            + "|\(token == nil ? 0 : 1)"
    }

    private func copyrightDeadHit(
        song: Song, token: String?
    ) -> Bool {
        let key = copyrightDeadKey(song: song, token: token)
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        copyrightDeadCache = copyrightDeadCache.filter {
            now.timeIntervalSince($0.value) < 300
        }
        return copyrightDeadCache[key] != nil
    }

    private func markCopyrightDead(
        song: Song, token: String?
    ) {
        let key = copyrightDeadKey(song: song, token: token)
        lock.lock()
        copyrightDeadCache[key] = Date()
        lock.unlock()
    }

    func resolvePlayURL(
        song: Song, session: MusicSession?,
        quality: AudioQuality
    ) async throws -> AudioSource {
        let token = session?.credential
        // v154：定性版权下架 5 分钟内同登录状态直接
        // 同文案抛错（外层多轮重试快速失败，救援/
        // 跳歌不被无谓程数拖住；抛错类型与全程走完
        // 一致，PlaybackService 照常触发严格救援）。
        if copyrightDeadHit(song: song, token: token) {
            noteAuthProbe("play fail kind=copyright cached=1")
            throw MiguError.message(
                "咪咕版权下架，这首歌在咪咕已无法播放")
        }
        let pc = "https://app.c.nf.migu.cn/MIGUM3.0/strategy/pc/listen/v1.0"
        let legacy = "https://app.c.nf.migu.cn/MIGUM2.0/v2.0/content/listen-url"
        var routes: [ListenRoute] = []
        // 程 1 现行 pc（登录高音质 HQ→PQ，余 PQ）。
        if token != nil, quality != .standard {
            routes.append(ListenRoute(
                name: "pc", base: pc, token: token,
                tone: "HQ", style: .current))
        }
        routes.append(ListenRoute(
            name: "pc", base: pc, token: token,
            tone: "PQ", style: .current))
        // 程 2 安卓口径（头组+PQ→HQ 序）。
        routes.append(ListenRoute(
            name: "android", base: pc, token: token,
            tone: "PQ", style: .android))
        if quality != .standard {
            routes.append(ListenRoute(
                name: "android", base: pc, token: token,
                tone: "HQ", style: .android))
        }
        // 程 3 匿名（已登录才有增量：去 token 试
        // 免费/试听放行；未登录程 1 已是匿名）。
        if token != nil {
            routes.append(ListenRoute(
                name: "anon", base: pc, token: nil,
                tone: "PQ", style: .current))
        }
        // 程 4 旧 listen-url 端点（真实 copyrightId）。
        routes.append(ListenRoute(
            name: "listen-url", base: legacy, token: token,
            tone: "PQ", style: .current))
        // 程 5 LQ 低档（免费档优先放行同安卓思路）。
        routes.append(ListenRoute(
            name: "pc", base: pc, token: token,
            tone: "LQ", style: .current))

        var sawVIP = false
        var saw440000 = false
        var sawExpired = false
        var sawLogin = false
        var sawRemoved = false
        var sawCopyrightDialog = false
        var sawResource = false
        var networkCount = 0
        var parseCount = 0
        var triedCount = 0
        var copyrightCount = 0
        var copyrightRouteNames: Set<String> = []
        var allTriedCopyright = true
        var lastOtherDialog = ""
        var codeChain: [String] = []
        for route in routes {
            triedCount += 1
            let json: [String: Any]
            do {
                json = try await listen(song: song, route: route)
            } catch {
                if error is CancellationError { throw error }
                // 传输/解析失败只记分类，不记原始错误串
                // （防 URL/凭证类信息进探针）。
                let text = error.localizedDescription
                let kind: RefusalKind =
                    text.contains("响应不可解析")
                    ? .parse : .network
                if kind == .parse {
                    parseCount += 1
                } else {
                    networkCount += 1
                }
                allTriedCopyright = false
                codeChain.append(kind.rawValue)
                noteAuthProbe(
                    "play route=\(route.name) tone=\(route.tone) "
                    + "ref=\(kind.rawValue) url=0")
                continue
            }
            let code = Self.str(json, "code")
            let data = Self.obj(json, "data")
            let urlText = Self.str(data, "url")
            let lrcURL = Self.str(data, "lrcUrl")
            if !lrcURL.isEmpty {
                lock.lock()
                lyricURLCache[song.id] = lrcURL
                lock.unlock()
            }
            let cannotCode = Self.str(data, "cannotCode")
            let auditions = Double(
                Self.str(data, "auditionsLength")) ?? 0
            var dialog = Self.str(
                Self.obj(data, "dialogInfo"), "text")
            if dialog.isEmpty { dialog = Self.str(json, "info") }
            let dialogProbe = dialog.isEmpty
                ? "-"
                : String(dialog.prefix(30))
                    .replacingOccurrences(of: " ", with: "_")
            let kind = Self.refusalKind(
                code: code, cannotCode: cannotCode,
                dialog: dialog)
            noteAuthProbe(
                "play route=\(route.name) tone=\(route.tone) "
                + "code=\(code.isEmpty ? "-" : code) "
                + "cannot=\(cannotCode.isEmpty ? "-" : cannotCode) "
                + "url=\(urlText.isEmpty ? 0 : 1) "
                + "ref=\(urlText.isEmpty ? kind.rawValue : "ok") "
                + "dialog=\(dialogProbe)")
            if !urlText.isEmpty,
               let url = Song.normalizedCoverURL(urlText) {
                if auditions > 0 {
                    noteAuthProbe(
                        "play trial route=\(route.name) "
                        + "tone=\(route.tone)")
                }
                let ext = url.pathExtension.lowercased()
                return AudioSource(
                    url: url, md5: nil,
                    format: ext.isEmpty ? "mp3" : ext,
                    quality: quality, isDolby: false,
                    isFromCache: false, cacheKey: nil)
            }
            codeChain.append(code.isEmpty ? "-" : code)
            if code == "440000" { saw440000 = true }
            switch kind {
            case .copyright:
                copyrightCount += 1
                copyrightRouteNames.insert(route.name)
            case .copyrightDialog:
                sawCopyrightDialog = true
                allTriedCopyright = false
            case .removed:
                sawRemoved = true
                allTriedCopyright = false
            case .expired:
                // anon 探针程无 token，其登录类文案不
                // 代表会话状态，不计（防误报登录过期）。
                if route.token != nil || token == nil {
                    sawExpired = true
                }
                allTriedCopyright = false
            case .vip:
                sawVIP = true
                allTriedCopyright = false
            case .login:
                if route.token != nil || token == nil {
                    sawLogin = true
                }
                allTriedCopyright = false
            case .resource:
                sawResource = true
                allTriedCopyright = false
            case .refused:
                if !dialog.isEmpty {
                    lastOtherDialog = dialog
                }
                allTriedCopyright = false
            case .other:
                if !dialog.isEmpty {
                    lastOtherDialog = dialog
                }
                allTriedCopyright = false
            case .network, .parse:
                allTriedCopyright = false
            }
            // v154 提前判死真值表（防误杀）：
            // 已试程全部 copyright（440000+版权文案
            // 一致）且 ≥2 程且跨 ≥2 种程名
            // （pc/android/anon/listen-url 至少两种，
            // 同程名换音质不算独立证据）→ 定性版权
            // 下架，余程不再发（LQ 只会回 444001）；
            // 任一程非 copyright（会员/网络/其他码）
            // → 不判死，走完全程再分类；
            // 单程 copyright → 不判死，继续试余程。
            if allTriedCopyright, copyrightCount >= 2,
               copyrightRouteNames.count >= 2 {
                markCopyrightDead(song: song, token: token)
                noteAuthProbe(
                    "play fail kind=copyright "
                    + "tried=\(triedCount)/\(routes.count) "
                    + "codes=\(codeChain.joined(separator: ",")) "
                    + "early=1")
                throw MiguError.message(
                    "咪咕版权下架，这首歌在咪咕已无法播放")
            }
        }
        // v154 全程无 url 文案真值表（不裸码，码只进
        // 探针；版权优先于登录/会员，防误报登录过期）：
        // 任一程 copyright/copyrightDialog
        //   → 咪咕版权下架（全程一致定性时入 5 分钟
        //     记忆；混合程只报文案不入记忆）；
        // removed → 已下架；expired（290001/失效文案）
        //   → 登录失效；login → 需要登录；
        // vip → 会员专属（未登录/已登录分文案）；
        // other dialog → 服务端原话；
        // 440000 无文案 → 拒绝且未说明原因（不猜会员）；
        // resource 且无传输失败 → 资源类型错误；
        // 有 network → 网络失败（resource 只是 LQ 档
        //   位信息，不掩盖高档位网络未知）；
        // parse → 响应异常；其余 → 未返回地址。
        // 抛错一律 MiguError.message：MusicSourceAPI
        // 原样上抛，PlaybackService.enterFailedState
        // 无条件 noteFailureAndScheduleSkip（2 秒跳
        // 下一首 + 后台严格跨平台救援补播），版权
        // 下架属真不能播、照常触发救援，不被吞。
        let summary = "tried=\(triedCount)/\(routes.count) "
            + "codes=\(codeChain.joined(separator: ","))"
        if copyrightCount > 0 || sawCopyrightDialog {
            if allTriedCopyright, copyrightCount >= 2,
               copyrightRouteNames.count >= 2 {
                markCopyrightDead(song: song, token: token)
            }
            noteAuthProbe(
                "play fail kind=copyright \(summary)")
            throw MiguError.message(
                "咪咕版权下架，这首歌在咪咕已无法播放")
        }
        if sawRemoved {
            noteAuthProbe("play fail kind=removed \(summary)")
            throw MiguError.message(
                "咪咕这首歌已下架，无法播放")
        }
        if sawExpired {
            noteAuthProbe("play fail kind=expired \(summary)")
            throw MiguError.message(
                "咪咕登录已失效，请重新登录后再播")
        }
        if sawLogin {
            noteAuthProbe("play fail kind=login \(summary)")
            throw MiguError.message(
                "咪咕这首歌需要登录后播放，请先登录咪咕账号")
        }
        if sawVIP {
            noteAuthProbe("play fail kind=vip \(summary)")
            throw MiguError.message(
                token == nil
                    ? "咪咕这首歌需要会员，请先登录咪咕账号"
                    : "咪咕这首歌需要会员专属权益，"
                        + "当前账号无法播放整曲")
        }
        if !lastOtherDialog.isEmpty {
            noteAuthProbe("play fail kind=other \(summary)")
            throw MiguError.message(
                "咪咕无法播放：\(lastOtherDialog)")
        }
        if saw440000 {
            noteAuthProbe("play fail kind=refused \(summary)")
            throw MiguError.message(
                "咪咕拒绝播放这首歌，服务端未说明原因"
                    + "（可能已下架或权益未生效）")
        }
        if sawResource, networkCount == 0, parseCount == 0 {
            noteAuthProbe("play fail kind=resource \(summary)")
            throw MiguError.message(
                "咪咕该播放资源不可用（资源类型错误），"
                    + "这首歌暂时无法播放")
        }
        if networkCount > 0 {
            noteAuthProbe("play fail kind=network \(summary)")
            throw MiguError.message(
                "咪咕网络请求失败，请检查网络后重试")
        }
        if parseCount > 0 {
            noteAuthProbe("play fail kind=parse \(summary)")
            throw MiguError.message(
                "咪咕服务端响应异常，请稍后重试")
        }
        if sawResource {
            noteAuthProbe("play fail kind=resource \(summary)")
            throw MiguError.message(
                "咪咕该播放资源不可用（资源类型错误），"
                    + "这首歌暂时无法播放")
        }
        noteAuthProbe("play fail kind=unknown \(summary)")
        throw MiguError.message(
            "咪咕未返回播放地址，这首歌暂时无法播放"
                + "（可能已下架）")
    }

    func lyrics(
        song: Song, session: MusicSession?
    ) async throws -> String {
        lock.lock()
        var lrcURL = lyricURLCache[song.id] ?? ""
        lock.unlock()
        if lrcURL.isEmpty {
            let json = try await listen(
                song: song,
                route: ListenRoute(
                    name: "pc",
                    base: "https://app.c.nf.migu.cn/MIGUM3.0/strategy/pc/listen/v1.0",
                    token: session?.credential,
                    tone: "PQ", style: .current))
            lrcURL = Self.str(Self.obj(json, "data"), "lrcUrl")
            if !lrcURL.isEmpty {
                lock.lock()
                lyricURLCache[song.id] = lrcURL
                lock.unlock()
            }
        }
        guard !lrcURL.isEmpty,
              let url = URL(string: lrcURL) else {
            throw MiguError.message("咪咕这首歌没有歌词")
        }
        let (data, _) = try await rawRequest(
            method: "GET", url: url, token: nil)
        guard let text = String(data: data, encoding: .utf8),
              text.contains("[") else {
            throw MiguError.message("咪咕这首歌没有歌词")
        }
        noteAuthProbe("lyric ok len=\(text.count)")
        return text
    }

    // MARK: - 登录（官方页短 token 换 pacmtoken）

    func exchangeShortToken(
        _ shortToken: String
    ) async throws -> MusicSession {
        noteLoginProbe("exchange start")
        guard let url = Self.makeURL(
            "https://c.musicapp.migu.cn/user/h5/token-validate/v3.0",
            query: [
                ("token", shortToken), ("type", "2"),
                ("sourceId", "220029"),
                ("activityId", "MUSIC-WWW"),
            ]) else { throw MiguError.message("咪咕登录地址无效") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in Self.baseHeaders(token: nil) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(
            UUID().uuidString, forHTTPHeaderField: "deviceId")
        // v150 探针：换取 http/code/pacm 来源只记形状不记值；
        // 网络层抛错也落探针并给明确文案，不再裸抛系统错误。
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared
                .data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let nsError = error as NSError
            noteLoginProbe(
                "exchange netfail code=\(nsError.code) "
                + "domain=\(nsError.domain)")
            throw MiguError.message(
                "咪咕登录换取凭证失败（网络错误码 \(nsError.code)），"
                + "检查网络后重新登录")
        }
        let http = response as? HTTPURLResponse
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] ?? [:]
        var pacm = http?.value(
            forHTTPHeaderField: "pacmtoken") ?? ""
        if pacm.isEmpty,
           let cookie = http?.value(
               forHTTPHeaderField: "Set-Cookie") {
            for part in cookie.components(separatedBy: ";") {
                let trimmed = part.trimmingCharacters(
                    in: .whitespaces)
                if trimmed.hasPrefix("pacmtoken=") {
                    pacm = String(
                        trimmed.dropFirst("pacmtoken=".count))
                }
            }
        }
        var pacmSource = pacm.isEmpty ? "none" : "header/cookie"
        let dataObj = Self.obj(json, "data")
        if pacm.isEmpty { pacm = Self.str(dataObj, "pacmtoken") }
        if pacm.isEmpty { pacm = Self.str(dataObj, "pacToken") }
        if pacmSource == "none", !pacm.isEmpty {
            pacmSource = "body"
        }
        noteLoginProbe(
            "exchange http=\(http?.statusCode ?? -1) "
            + "code=\(Self.str(json, "code")) "
            + "pacm=\(pacmSource) len=\(data.count) "
            + "keys=[\(json.keys.sorted().joined(separator: ","))]")
        guard !pacm.isEmpty else {
            throw MiguError.message(
                "咪咕登录未拿到凭证（错误码 "
                + "\(Self.str(json, "code"))），请重新登录")
        }
        var accountID = Self.str(dataObj, "userId")
        var nickname = ""
        if let infoURL = Self.makeURL(
            "https://app.u.nf.migu.cn/pc/user/h5/queryUserInfo/v1.0",
            query: []),
           let info = try? await jsonRequest(
               method: "GET", url: infoURL, token: pacm) {
            let item = Self.obj(
                Self.obj(info, "data"), "userInfoItem")
            let infoID = Self.str(item, "userId")
            if !infoID.isEmpty { accountID = infoID }
            nickname = Self.str(item, "nickName")
        }
        noteLoginProbe(
            "exchange userinfo id=\(accountID.isEmpty ? 0 : 1) "
            + "nick=\(nickname.isEmpty ? 0 : 1)")
        expiredFlag = false
        var session = MusicSession(
            source: .migu,
            accountID: accountID.isEmpty ? "migu" : accountID,
            server: nil, provider: nil, revision: 1,
            credential: pacm, expiresAt: nil)
        session.displayName = nickname.isEmpty ? nil : nickname
        SessionStore.shared.save(session)
        noteLoginProbe("login ok")
        return session
    }

    /// 冷启动校验/续期 pacmtoken（轮换在传输层回存）。
    /// v152 畅听领取核对：安卓 Migu/MiguApi 无每日
    /// 畅听领取接口（grep 畅听/checkin/claim 均无），
    /// 开源仓（MiguWave/music-lib/mxget）亦无领取
    /// 端点事实——「无限畅听」为官方 App 内登录领
    /// 会员活动，无公开协议。故不臆造领取端点，
    /// 冷启动只校验 token；440000 文案已引导用户
    /// 在官方 App 确认权益。待真机/新协议事实再接。
    func validateTokenIfNeeded() async {
        guard let session = SessionStore.shared
                .session(for: .migu),
              let token = session.credential, !token.isEmpty,
              !expiredFlag else { return }
        guard let url = Self.makeURL(
            "https://c.musicapp.migu.cn/mgateway/api/checkPacMtoken",
            query: []) else { return }
        if let json = try? await jsonRequest(
            method: "GET", url: url, token: token) {
            noteAuthProbe(
                "check token code=\(Self.str(json, "code"))")
        }
    }

    // MARK: - 收藏

    // v151 收藏多程兜底。真机实证（v150）：登录/search/
    // token 轮换均 ok，home-page 只回 code,data,info 且
    // 全树无 playlistId/actionUrl → 根因在「我喜欢歌单
    // 定位」一程：id 键名/嵌套形状与 v147 假设不符
    // （已实测排除登录与搜索）。开源协议事实：旧歌单 id
    // 键名为 musicListId、歌单歌曲 contentList[]
    // （musicListContent.do）、resourceinfo type=2021
    // 只回歌单元数据。安卓口径（apk-work juhe-phone
    // MiguApi/Migu.java 已核）：开源无可靠咪咕收藏
    // 服务端协议，安卓收藏走本地账本、不拉服务端
    // 「我喜欢」；iOS 本版仍按多候选键名+多端点兜底
    // 尝试服务端拉取，探针只记键名/路径/计数，
    // 不记值与凭证。若真机全程无候选无歌，应按安卓
    // 口径改本地账本（需上层拍板，不在本文件内）。
    //
    // 真值表（任一程出歌即成功，顺序即优先级）：
    // 缓存 id 出歌>0            → 成功 route=cached
    // 缓存 id 出歌=0            → 清缓存，继续下程
    // home/list 候选标题含喜欢  → 先试该候选，出歌成功
    //                              并缓存其 id
    // 候选无标题命中            → 按序试（≤6 个），出歌
    //                              成功；仅当全程只有一个
    //                              候选时才缓存 id，防错绑
    // home 内喜欢上下文直嵌歌曲 → 成功 route=home-embed
    // 直拉端点出歌>0            → 成功 route=direct-*
    // 全部无歌但有歌单接口
    //   code=000000 空回        → 空收藏成功 count=0
    // 全部无歌且无空回证据      → 抛错，探针留每程形状

    private struct PlaylistCandidate {
        let id: String
        let titleHit: Bool
        let strong: Bool
        let path: String
        let key: String
        let order: Int
        var rank: Int {
            switch (titleHit, strong) {
            case (true, true): return 0
            case (true, false): return 1
            case (false, true): return 2
            case (false, false): return 3
            }
        }
    }

    private static func isLikedTitle(_ text: String) -> Bool {
        if text.contains("喜欢") || text.contains("收藏") {
            return true
        }
        let lower = text.lowercased()
        return lower.contains("favorite")
            || lower.contains("favourite")
            || lower.contains("my like")
            || lower.contains("liked")
    }

    /// 深搜歌单候选：强键名直接收，弱键名（id/resId 等）
    /// 须有喜欢标题或歌单伴随字段（曲数/歌单名）才收，
    /// 防把歌曲/歌手 id 误当歌单。path 只含键名与下标。
    private static func playlistCandidates(
        _ json: [String: Any]
    ) -> [PlaylistCandidate] {
        let strongKeys = [
            "playlistId", "musicListId", "musiclistId",
            "playListId", "sheetId", "listId",
        ]
        let weakKeys = ["id", "resId", "resourceId"]
        let titleKeys = [
            "title", "name", "playlistName", "musicListName",
            "listName", "sheetName", "subTitle", "desc",
        ]
        let urlKeys = [
            "actionUrl", "linkUrl", "jumpUrl", "h5Url",
            "url", "scheme",
        ]
        let companionKeys = [
            "musicNum", "songCount", "count", "totalCount",
            "musicListName", "playlistName", "sheetName",
        ]
        var found: [PlaylistCandidate] = []
        var order = 0
        func record(
            _ id: String, _ titleHit: Bool, _ strong: Bool,
            _ path: String, _ key: String
        ) {
            let trimmed = id.trimmingCharacters(
                in: .whitespaces)
            guard !trimmed.isEmpty, trimmed != "0" else {
                return
            }
            order += 1
            found.append(PlaylistCandidate(
                id: trimmed, titleHit: titleHit,
                strong: strong, path: path, key: key,
                order: order))
        }
        func walk(
            _ value: Any, _ path: String,
            _ contextHit: Bool, _ depth: Int
        ) {
            guard depth <= 9 else { return }
            if let dict = value as? [String: Any] {
                let title = titleKeys
                    .map { str(dict, $0) }
                    .joined(separator: " ")
                let hit = contextHit || isLikedTitle(title)
                let hasCompanion = companionKeys.contains {
                    dict[$0] != nil
                }
                // 歌曲条目本身不产候选（防 contentId 邻居
                // 弱键误收）；强键在歌曲上亦无意义。
                let isSong = !str(dict, "contentId").isEmpty
                    && !str(dict, "copyrightId").isEmpty
                if !isSong {
                    for key in strongKeys {
                        record(
                            str(dict, key), hit, true,
                            path, key)
                    }
                    if hit || hasCompanion {
                        for key in weakKeys {
                            record(
                                str(dict, key), hit, false,
                                path, key)
                        }
                    }
                    for key in urlKeys {
                        let text = str(dict, key)
                        guard text.contains("=") else {
                            continue
                        }
                        for param in [
                            "playlistId", "musicListId",
                            "listId",
                        ] {
                            if let range = text.range(
                                of: param + "=") {
                                record(
                                    String(text[
                                        range.upperBound...]
                                        .prefix(while: {
                                            $0.isNumber
                                                || $0.isLetter
                                                || $0 == "_"
                                                || $0 == "-"
                                        })),
                                    hit, true, path,
                                    key + "?" + param)
                            }
                        }
                        let lower = text.lowercased()
                        if hit || lower.contains("playlist")
                            || lower.contains("musiclist")
                            || lower.contains("like")
                            || lower.contains("favorite"),
                           let range = text.range(of: "id=") {
                            record(
                                String(text[
                                    range.upperBound...]
                                    .prefix(while: {
                                        $0.isNumber
                                            || $0.isLetter
                                            || $0 == "_"
                                            || $0 == "-"
                                    })),
                                hit, false, path, key + "?id")
                        }
                    }
                }
                for key in dict.keys.sorted() {
                    if let nested = dict[key] {
                        walk(
                            nested, path + "." + key, hit,
                            depth + 1)
                    }
                }
            } else if let array = value as? [Any] {
                for (index, nested) in array.enumerated() {
                    walk(
                        nested, path + "[\(index)]",
                        contextHit, depth + 1)
                }
            }
        }
        walk(json, "$", false, 0)
        var seen = Set<String>()
        return found
            .sorted {
                $0.rank != $1.rank
                    ? $0.rank < $1.rank
                    : $0.order < $1.order
            }
            .filter { seen.insert($0.id).inserted }
    }

    /// 喜欢上下文内直嵌的歌曲数组（home 页可能直接带
    /// 「我喜欢」模块歌曲）；无喜欢上下文不收，防推荐
    /// 歌曲冒充收藏。
    private static func embeddedLikedSongs(
        _ json: [String: Any]
    ) -> [Song] {
        var result: [Song] = []
        func walk(
            _ value: Any, _ contextHit: Bool, _ depth: Int
        ) {
            guard depth <= 9, result.isEmpty else { return }
            if let dict = value as? [String: Any] {
                let title = [
                    "title", "name", "playlistName",
                    "musicListName", "listName", "sheetName",
                ].map { str(dict, $0) }
                    .joined(separator: " ")
                let hit = contextHit || isLikedTitle(title)
                if hit {
                    let items = deepSongItems(dict)
                    let songs = items.compactMap(parseSong)
                    if !songs.isEmpty {
                        result = songs
                        return
                    }
                }
                for nested in dict.values {
                    walk(nested, hit, depth + 1)
                    if !result.isEmpty { return }
                }
            } else if let array = value as? [Any] {
                for nested in array {
                    walk(nested, contextHit, depth + 1)
                    if !result.isEmpty { return }
                }
            }
        }
        walk(json, false, 0)
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    /// 形状探针：code + 顶层键 + data 内层键（只键名，
    /// 截断防链溢出），不记任何值。
    private static func shapeProbe(
        _ label: String, _ json: [String: Any]
    ) -> String {
        func keysText(_ dict: [String: Any]) -> String {
            let keys = dict.keys.sorted()
            var text = keys.prefix(24).joined(separator: ",")
            if keys.count > 24 {
                text += ",+\(keys.count - 24)"
            }
            return text
        }
        var dataText = "none"
        if let data = json["data"] as? [String: Any] {
            dataText = "{\(keysText(data))}"
        } else if let data = json["data"] as? [Any] {
            dataText = "arr\(data.count)"
        } else if json["data"] != nil {
            dataText = "scalar"
        }
        return "\(label) code=\(str(json, "code")) "
            + "keys=[\(keysText(json))] data=\(dataText)"
    }

    private static func candidateProbe(
        _ label: String, _ candidates: [PlaylistCandidate]
    ) -> String {
        let shown = candidates.prefix(6).map {
            "\($0.path):\($0.key)"
                + ($0.titleHit ? ":hit" : "")
                + ($0.strong ? "" : ":weak")
        }.joined(separator: ";")
        return "\(label) cand=\(candidates.count)"
            + (shown.isEmpty ? "" : " [\(shown)]")
    }

    /// 收藏总数提取：顶层/data 内 total 类键
    /// （total/totalCount/musicNum/songCount），
    /// 只作分页终止参考，拿不到回 0 靠 added 判停。
    private static func totalCount(
        _ json: [String: Any]
    ) -> Int {
        let keys = ["total", "totalCount", "musicNum",
                    "songCount", "totalNum"]
        var scopes: [[String: Any]] = [json, obj(json, "data")]
        if let data = json["data"] as? [String: Any] {
            for value in data.values {
                if let dict = value as? [String: Any] {
                    scopes.append(dict)
                }
            }
        }
        for scope in scopes {
            for key in keys {
                if let value = Int(str(scope, key)),
                   value > 0 {
                    return value
                }
            }
        }
        return 0
    }

    /// 按歌单 id 拉歌：先现行 my/playlist/song，空回再试
    /// 旧 musicListContent（musicListId 参数，contentList
    /// 形状）。回 (歌曲, 是否有 code=000000 空回证据)。
    /// v152 分页：用户实证原平台 166 首只拉回 50——
    /// pageSize=100 但服务端封顶 50/页，旧终止
    /// items.count<100 首屏即停。改终止真值表：
    /// added>0 且 (total=0 或 songs<total) → 继续翻页；
    /// added=0（空页/服务端忽略 pageNo 重复页）→ 停；
    /// songs>=total>0 → 停；页数上限 50 防死循环。
    /// 每页探针 items/added/songs/total，路由收尾
    /// 记封面命中 cover=n/total 与命中键。
    /// v153 步长修正：v152 真机 p1/p2 各 50、p3 空
    /// total=169 停在 100——服务端偏移按请求的
    /// pageSize 算 offset=(pageNo-1)*100，封顶回 50
    /// 漏 [50,100) 与 [150,169)。pageSize 改 50
    /// 与封顶一致，偏移连续；首頁 items 在 [10,50)
    /// 且未达 total 说明封顶更小，以 items 为步长
    /// 清空重拉一次（cap-restart），防同病跳段。
    /// 真值表：items=0 不重启；达 total 不重启；
    /// 解析丢歌 items=49 重启 size=49 仍连续。
    private func fetchPlaylistSongs(
        token: String, playlistID: String, label: String
    ) async throws -> (songs: [Song], emptyOK: Bool) {
        var emptyOK = false
        let routes: [(String, String, String)] = [
            ("my-song",
             "https://app.c.nf.migu.cn/resource/h5/my/playlist/song/v1.0",
             "playlistId"),
            ("list-content",
             "https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/musicListContent.do",
             "musicListId"),
        ]
        for (route, base, idKey) in routes {
            var pairs: [(song: Song, key: String)] = []
            var seen = Set<String>()
            var total = 0
            var page = 1
            var pageSize = 50
            var capRestarted = false
            while page <= 100 {
                guard let url = Self.makeURL(base, query: [
                    ("pageNo", String(page)),
                    ("pageSize", String(pageSize)),
                    (idKey, playlistID),
                ]) else { break }
                let json = try await jsonRequest(
                    method: "GET", url: url, token: token)
                if Self.str(json, "code") == "000000" {
                    emptyOK = true
                }
                let pageTotal = Self.totalCount(json)
                if pageTotal > 0 { total = pageTotal }
                let items = Self.deepSongItems(json)
                var added = 0
                for item in items {
                    guard let parsed =
                            Self.parseSongWithCover(item),
                          !seen.contains(parsed.song.id)
                    else { continue }
                    seen.insert(parsed.song.id)
                    pairs.append(parsed)
                    added += 1
                }
                noteLikedProbe(
                    "\(label)/\(route) p\(page) "
                    + "size=\(pageSize) "
                    + "code=\(Self.str(json, "code")) "
                    + "items=\(items.count) added=\(added) "
                    + "songs=\(pairs.count) total=\(total)")
                if page == 1, !capRestarted,
                   items.count >= 10,
                   items.count < pageSize,
                   total == 0 || pairs.count < total {
                    capRestarted = true
                    pageSize = items.count
                    pairs = []
                    seen = []
                    page = 1
                    noteLikedProbe(
                        "\(label)/\(route) cap-restart "
                        + "size=\(pageSize) total=\(total)")
                    continue
                }
                if added == 0 { break }
                if total > 0, pairs.count >= total { break }
                page += 1
            }
            if !pairs.isEmpty {
                noteLikedProbe(
                    "\(label)/\(route) "
                    + Self.coverProbe(pairs))
                return (pairs.map { $0.song }, emptyOK)
            }
        }
        return ([], emptyOK)
    }

    func likedSongs(session: MusicSession) async throws
        -> (songs: [Song], total: Int, claimName: String) {
        guard let token = session.credential, !token.isEmpty
        else { throw MiguError.message("咪咕未登录") }
        lastLikedProbe = ""
        noteLikedProbe("start")
        var sawEmptyOK = false
        var triedIDs = Set<String>()
        var totalCandidates = 0
        func finish(
            _ songs: [Song], _ route: String
        ) -> (songs: [Song], total: Int, claimName: String) {
            // v148：不重打伪时间，无真实时间留 nil 走
            // 组装层首次见面打戳持久化。
            let coverHit = songs.filter {
                $0.coverURL != nil
            }.count
            noteLikedProbe(
                "ok count=\(songs.count) route=\(route) "
                + "cover=\(coverHit)/\(songs.count)")
            return (songs, songs.count, "我喜欢的音乐")
        }
        do {
            // 程 1：缓存 id。
            if let cached = defaults.string(
                forKey: "juhe.mg.likedPlaylistId"),
               !cached.isEmpty {
                triedIDs.insert(cached)
                let fetched = try await fetchPlaylistSongs(
                    token: token, playlistID: cached,
                    label: "cached")
                if !fetched.songs.isEmpty {
                    return finish(fetched.songs, "cached")
                }
                sawEmptyOK = sawEmptyOK || fetched.emptyOK
                defaults.removeObject(
                    forKey: "juhe.mg.likedPlaylistId")
                noteLikedProbe("cached empty, cleared")
            }
            // 程 2/3：home-page + 我的歌单列表候选端点，
            // 每程深搜候选并逐个试拉；home 另查直嵌歌曲。
            let listRoutes: [(String, String, Bool)] = [
                ("home2",
                 "https://app.c.nf.migu.cn/pc/user/home-page/v2.0",
                 true),
                ("my-list",
                 "https://app.c.nf.migu.cn/resource/h5/my/playlist/v1.0",
                 false),
                ("my-playlist",
                 "https://app.c.nf.migu.cn/pc/user/my-playlist/v1.0",
                 false),
                ("playlist-list",
                 "https://app.c.nf.migu.cn/pc/user/playlist/list/v1.0",
                 false),
                ("home1",
                 "https://app.c.nf.migu.cn/pc/user/home-page/v1.0",
                 true),
            ]
            for (label, base, isHome) in listRoutes {
                guard let url = Self.makeURL(base, query: [
                    ("pageNo", "1"), ("pageSize", "100"),
                ]) else { continue }
                let json: [String: Any]
                do {
                    json = try await jsonRequest(
                        method: "GET", url: url, token: token)
                } catch {
                    if error is CancellationError {
                        throw error
                    }
                    noteLikedProbe(
                        "\(label) err "
                        + String(
                            error.localizedDescription
                                .prefix(60)))
                    continue
                }
                noteLikedProbe(Self.shapeProbe(label, json))
                let candidates = Self.playlistCandidates(json)
                    .filter { !triedIDs.contains($0.id) }
                totalCandidates += candidates.count
                noteLikedProbe(
                    Self.candidateProbe(label, candidates))
                for candidate in candidates.prefix(6) {
                    triedIDs.insert(candidate.id)
                    let fetched = try await fetchPlaylistSongs(
                        token: token,
                        playlistID: candidate.id,
                        label: label)
                    if !fetched.songs.isEmpty {
                        if candidate.titleHit
                            || totalCandidates == 1 {
                            defaults.set(
                                candidate.id,
                                forKey:
                                    "juhe.mg.likedPlaylistId")
                        }
                        return finish(
                            fetched.songs,
                            label + ":"
                                + (candidate.titleHit
                                    ? "hit" : "cand"))
                    }
                    sawEmptyOK = sawEmptyOK || fetched.emptyOK
                }
                // 候选全空后才收直嵌歌曲：候选拉全量
                // 优先，直嵌可能只是预览片段。
                if isHome {
                    let embedded = Self.embeddedLikedSongs(json)
                    if !embedded.isEmpty {
                        return finish(embedded, label + "-embed")
                    }
                }
                // 首程 home2 已出喜欢候选却全空时仍继续
                // 后程；无候选更要继续（v150 即此形）。
            }
            // 程 4：收藏歌曲直拉候选端点（无歌单 id）。
            let directRoutes: [(String, String)] = [
                ("direct-my-song",
                 "https://app.c.nf.migu.cn/resource/h5/my/playlist/song/v1.0"),
                ("direct-like",
                 "https://app.c.nf.migu.cn/pc/user/like-song/v1.0"),
                ("direct-my-like",
                 "https://app.c.nf.migu.cn/resource/h5/my/like/song/v1.0"),
            ]
            for (label, base) in directRoutes {
                var pairs: [(song: Song, key: String)] = []
                var seen = Set<String>()
                var total = 0
                var page = 1
                while page <= 100 {
                    guard let url = Self.makeURL(base, query: [
                        ("pageNo", String(page)),
                        // v153：同主路步长修正，pageSize
                        // 与服务端封顶 50 一致防跳段。
                        ("pageSize", "50"),
                    ]) else { break }
                    let json: [String: Any]
                    do {
                        json = try await jsonRequest(
                            method: "GET", url: url,
                            token: token)
                    } catch {
                        if error is CancellationError {
                            throw error
                        }
                        noteLikedProbe(
                            "\(label) err "
                            + String(
                                error.localizedDescription
                                    .prefix(60)))
                        break
                    }
                    if page == 1 {
                        noteLikedProbe(
                            Self.shapeProbe(label, json))
                        // 直拉空回不作空收藏证据：
                        // 端点可能不存在/需 id。
                    }
                    let pageTotal = Self.totalCount(json)
                    if pageTotal > 0 { total = pageTotal }
                    let items = Self.deepSongItems(json)
                    var added = 0
                    for item in items {
                        guard let parsed =
                                Self.parseSongWithCover(item),
                              !seen.contains(parsed.song.id)
                        else { continue }
                        seen.insert(parsed.song.id)
                        pairs.append(parsed)
                        added += 1
                    }
                    // v152：同 fetchPlaylistSongs 分页
                    // 真值表，added=0 或达 total 才停，
                    // 不认 items<pageSize（服务端封顶
                    // 50/页会截断 166 首收藏）。
                    noteLikedProbe(
                        "\(label) p\(page) size=50 "
                        + "items=\(items.count) "
                        + "added=\(added) "
                        + "songs=\(pairs.count) "
                        + "total=\(total)")
                    if added == 0 { break }
                    if total > 0, pairs.count >= total {
                        break
                    }
                    page += 1
                }
                noteLikedProbe(
                    "\(label) songs=\(pairs.count) "
                    + Self.coverProbe(pairs))
                if !pairs.isEmpty {
                    return finish(pairs.map { $0.song }, label)
                }
            }
            if sawEmptyOK {
                return finish([], "empty-ok")
            }
            throw MiguError.message(
                "咪咕未返回我喜欢歌单，收藏同步失败")
        } catch {
            if error is CancellationError { throw error }
            noteLikedProbe(
                "fail \(error.localizedDescription)")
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
        guard let result = try? await likedSongs(session: session)
        else { return nil }
        let value = "c\(result.total)|"
            + (result.songs.first?.id ?? "")
        lock.lock()
        fingerprintCache = (value, Date())
        lock.unlock()
        return value
    }

    func setCollected(
        song: Song, collected: Bool, session: MusicSession
    ) async throws {
        guard let token = session.credential, !token.isEmpty
        else { throw MiguError.message("咪咕未登录") }
        let contentID = song.miguContentId ?? song.id
        if collected {
            guard let url = Self.makeURL(
                "https://app.c.nf.migu.cn/pc/user/api/add-music-list-song/v1.0",
                query: []) else {
                throw MiguError.message("咪咕收藏地址无效")
            }
            let body = try JSONSerialization.data(
                withJSONObject: ["contentIds": [contentID]])
            let json = try await jsonRequest(
                method: "POST", url: url, token: token,
                body: body, contentType: "application/json")
            noteAuthProbe(
                "like add code=\(Self.str(json, "code"))")
        } else {
            guard let url = Self.makeURL(
                "https://app.c.nf.migu.cn/pc/user/h5-import-musiclist/v1.0",
                query: []) else {
                throw MiguError.message("咪咕收藏地址无效")
            }
            let body = try JSONSerialization.data(
                withJSONObject: [
                    "channel": "23", "contentId": contentID,
                    "songflag": "2",
                ])
            let json = try await jsonRequest(
                method: "POST", url: url, token: token,
                body: body, contentType: "application/json")
            noteAuthProbe(
                "like delete code=\(Self.str(json, "code"))")
        }
        // 写后复查：指纹缓存作废后拉全量核对。
        lock.lock()
        fingerprintCache = nil
        lock.unlock()
        let verify = try await likedSongs(session: session)
        let present = verify.songs.contains { $0.id == song.id }
        guard present == collected else {
            throw MiguError.message(
                "咪咕收藏未确认：服务端列表尚未更新")
        }
        noteAuthProbe("like confirmed value=\(present ? 1 : 0)")
    }
}
