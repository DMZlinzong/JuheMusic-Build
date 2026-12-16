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
        lastAuthProbe = chain(lastAuthProbe, stamp("mg-auth", event))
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
        let album = firstStr(["album", "albumName"])
        let duration = Double(
            firstStr(["duration", "length"])) ?? 0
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

    /// 按歌单 id 拉歌：先现行 my/playlist/song，空回再试
    /// 旧 musicListContent（musicListId 参数，contentList
    /// 形状）。回 (歌曲, 是否有 code=000000 空回证据)。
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
            var songs: [Song] = []
            var seen = Set<String>()
            var page = 1
            while page <= 20 {
                guard let url = Self.makeURL(base, query: [
                    ("pageNo", String(page)),
                    ("pageSize", "100"),
                    (idKey, playlistID),
                ]) else { break }
                let json = try await jsonRequest(
                    method: "GET", url: url, token: token)
                if Self.str(json, "code") == "000000" {
                    emptyOK = true
                }
                let items = Self.deepSongItems(json)
                var added = 0
                for item in items {
                    guard let song = Self.parseSong(item),
                          !seen.contains(song.id) else {
                        continue
                    }
                    seen.insert(song.id)
                    songs.append(song)
                    added += 1
                }
                if page == 1 {
                    noteLikedProbe(
                        "\(label)/\(route) "
                        + "code=\(Self.str(json, "code")) "
                        + "items=\(items.count) "
                        + "songs=\(songs.count)")
                }
                if added == 0 || items.count < 100 { break }
                page += 1
            }
            if !songs.isEmpty {
                return (songs, emptyOK)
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
            noteLikedProbe(
                "ok count=\(songs.count) route=\(route)")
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
                var songs: [Song] = []
                var seen = Set<String>()
                var page = 1
                while page <= 20 {
                    guard let url = Self.makeURL(base, query: [
                        ("pageNo", String(page)),
                        ("pageSize", "100"),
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
                    let items = Self.deepSongItems(json)
                    var added = 0
                    for item in items {
                        guard let song = Self.parseSong(item),
                              !seen.contains(song.id) else {
                            continue
                        }
                        seen.insert(song.id)
                        songs.append(song)
                        added += 1
                    }
                    if added == 0 || items.count < 100 {
                        break
                    }
                    page += 1
                }
                noteLikedProbe("\(label) songs=\(songs.count)")
                if !songs.isEmpty {
                    return finish(songs, label)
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
