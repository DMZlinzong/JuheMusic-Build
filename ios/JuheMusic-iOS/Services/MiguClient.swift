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
        lastAuthProbe = chain(lastAuthProbe, stamp("mg-auth", event))
    }
    func noteLikedProbe(_ event: String) {
        lastLikedProbe = stamp("mg-liked", event)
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

    private static func baseHeaders(
        token: String?
    ) -> [String: String] {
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
        body: Data? = nil, contentType: String? = nil
    ) async throws -> (Data, HTTPURLResponse?) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in Self.baseHeaders(token: token) {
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
                if !rotated.isEmpty, rotated != token,
                   var session = SessionStore.shared
                       .session(for: .migu) {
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
        body: Data? = nil, contentType: String? = nil
    ) async throws -> [String: Any] {
        let (data, _) = try await rawRequest(
            method: method, url: url, token: token,
            body: body, contentType: contentType)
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

    static func parseSong(_ item: [String: Any]) -> Song? {
        let contentID = str(item, "contentId")
        let copyrightID = str(item, "copyrightId")
        let title = str(item, "songName")
        guard !contentID.isEmpty, !copyrightID.isEmpty,
              !title.isEmpty else { return nil }
        var artist = ""
        if let singers = item["singerList"] as? [[String: Any]] {
            artist = singers
                .map { str($0, "name") }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
        }
        if artist.isEmpty { artist = str(item, "singerName") }
        let album = str(item, "album")
        let duration = Double(str(item, "duration")) ?? 0
        var cover = ""
        for key in ["img3", "img2", "img1", "img", "cover"] {
            cover = str(item, key)
            if !cover.isEmpty { break }
        }
        var song = Song(
            id: contentID, title: title,
            artist: artist.isEmpty ? "未知歌手" : artist,
            album: album.isEmpty ? nil : album,
            source: .migu, duration: duration,
            coverURL: Song.normalizedCoverURL(cover))
        song.miguContentId = contentID
        song.miguCopyrightId = copyrightID
        // v148：条目若带收藏时间字段取真值（无则 nil，
        // 组装层首次见面打戳兜底）。
        let favoriteTime = Song.extractFavoriteTime(from: [item])
        if favoriteTime > 0 { song.favoriteTime = favoriteTime }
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
            for key in ["contents", "list", "songs", "items",
                        "data", "result"] {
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
            for song in songs where !seen.contains(song.id) {
                seen.insert(song.id)
                collected.append(song)
            }
            if songs.count < 20 { break }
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
        var out: [Song] = []
        var seen = Set<String>()
        for item in items {
            guard let song = Self.parseSong(item),
                  !seen.contains(song.id) else { continue }
            seen.insert(song.id)
            out.append(song)
        }
        noteAuthProbe("search ok count=\(out.count)")
        return out
    }

    // MARK: - 取址 / 歌词

    private func listen(
        song: Song, token: String?, toneFlag: String
    ) async throws -> [String: Any] {
        guard let url = Self.makeURL(
            "https://app.c.nf.migu.cn/MIGUM3.0/strategy/pc/listen/v1.0",
            query: [
                ("resourceType", "2"),
                ("copyrightId", song.miguCopyrightId ?? ""),
                ("contentId", song.miguContentId ?? song.id),
                ("toneFlag", toneFlag), ("netType", "01"),
                ("scene", ""),
            ]) else { throw MiguError.message("咪咕取址地址无效") }
        return try await jsonRequest(
            method: "GET", url: url, token: token)
    }

    func resolvePlayURL(
        song: Song, session: MusicSession?,
        quality: AudioQuality
    ) async throws -> AudioSource {
        let token = session?.credential
        let tones = token == nil || quality == .standard
            ? ["PQ"] : ["HQ", "PQ"]
        var lastMessage = "咪咕未返回播放地址"
        for tone in tones {
            let json = try await listen(
                song: song, token: token, toneFlag: tone)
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
            let dialog = Self.str(
                Self.obj(data, "dialogInfo"), "text")
            if !urlText.isEmpty,
               let url = Song.normalizedCoverURL(urlText) {
                noteAuthProbe(
                    "play ok tone=\(tone)"
                    + (auditions > 0 ? " trial=1" : ""))
                let ext = url.pathExtension.lowercased()
                return AudioSource(
                    url: url, md5: nil,
                    format: ext.isEmpty ? "mp3" : ext,
                    quality: quality, isDolby: false,
                    isFromCache: false, cacheKey: nil)
            }
            if ["440013", "440022", "440014"].contains(cannotCode) {
                lastMessage = dialog.isEmpty
                    ? "咪咕这首歌需要会员（错误码 \(cannotCode)）"
                    : dialog
                noteAuthProbe(
                    "play vip-only code=\(cannotCode) tone=\(tone)")
                continue
            }
            if !dialog.isEmpty { lastMessage = dialog }
            noteAuthProbe(
                "play empty tone=\(tone) code="
                + "\(Self.str(json, "code")) cannot=\(cannotCode)")
        }
        throw MiguError.message(lastMessage)
    }

    func lyrics(
        song: Song, session: MusicSession?
    ) async throws -> String {
        lock.lock()
        var lrcURL = lyricURLCache[song.id] ?? ""
        lock.unlock()
        if lrcURL.isEmpty {
            let json = try await listen(
                song: song, token: session?.credential,
                toneFlag: "PQ")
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

    private func findLikedPlaylistID(
        token: String
    ) async throws -> String {
        if let cached = defaults.string(
            forKey: "juhe.mg.likedPlaylistId"), !cached.isEmpty {
            return cached
        }
        guard let url = Self.makeURL(
            "https://app.c.nf.migu.cn/pc/user/home-page/v2.0",
            query: []) else {
            throw MiguError.message("咪咕主页地址无效")
        }
        let json = try await jsonRequest(
            method: "GET", url: url, token: token)
        // 深搜：含「喜欢」上下文的 playlistId/actionUrl 优先，
        // 否则第一个 playlistId。字段路径待真机样本核对。
        var likedID = ""
        var firstID = ""
        func walk(_ value: Any, context: String, depth: Int) {
            guard depth <= 8 else { return }
            if let dict = value as? [String: Any] {
                let title = Self.str(dict, "title")
                    + Self.str(dict, "name")
                    + Self.str(dict, "playlistName")
                let ctx = context + title
                var candidate = Self.str(dict, "playlistId")
                if candidate.isEmpty {
                    let action = Self.str(dict, "actionUrl")
                    if let range = action.range(
                        of: "playlistId=") {
                        candidate = String(
                            action[range.upperBound...]
                                .prefix(while: {
                                    $0.isNumber || $0.isLetter
                                }))
                    }
                }
                if !candidate.isEmpty {
                    if firstID.isEmpty { firstID = candidate }
                    if ctx.contains("喜欢"), likedID.isEmpty {
                        likedID = candidate
                    }
                }
                for nested in dict.values {
                    walk(nested, context: ctx, depth: depth + 1)
                }
            } else if let array = value as? [Any] {
                for nested in array {
                    walk(nested, context: context, depth: depth + 1)
                }
            }
        }
        walk(json, context: "", depth: 0)
        let found = likedID.isEmpty ? firstID : likedID
        guard !found.isEmpty else {
            noteAuthProbe(
                "home-page no playlistId keys="
                + json.keys.sorted().joined(separator: ","))
            throw MiguError.message(
                "咪咕未返回我喜欢歌单，收藏同步失败")
        }
        defaults.set(found, forKey: "juhe.mg.likedPlaylistId")
        return found
    }

    func likedSongs(session: MusicSession) async throws
        -> (songs: [Song], total: Int, claimName: String) {
        guard let token = session.credential, !token.isEmpty
        else { throw MiguError.message("咪咕未登录") }
        do {
            let playlistID = try await findLikedPlaylistID(
                token: token)
            var songs: [Song] = []
            var seen = Set<String>()
            var page = 1
            while page <= 20 {
                guard let url = Self.makeURL(
                    "https://app.c.nf.migu.cn/resource/h5/my/playlist/song/v1.0",
                    query: [
                        ("pageNo", String(page)),
                        ("pageSize", "100"),
                        ("playlistId", playlistID),
                    ]) else { break }
                let json = try await jsonRequest(
                    method: "GET", url: url, token: token)
                let items = Self.deepSongItems(json)
                var added = 0
                for item in items {
                    guard let song = Self.parseSong(item),
                          !seen.contains(song.id) else { continue }
                    seen.insert(song.id)
                    songs.append(song)
                    added += 1
                }
                if added == 0 || items.count < 100 { break }
                page += 1
            }
            // v148：同汽水，不再重打 now-i 伪时间；无真实
            // 时间留 nil 走组装层首次见面打戳持久化。
            noteLikedProbe("ok count=\(songs.count)")
            return (songs, songs.count, "我喜欢的音乐")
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
