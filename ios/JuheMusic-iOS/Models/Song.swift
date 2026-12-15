import Foundation

/// v83 起四个平台：加酷狗（KugouClient，官网登录页收割登录）。
enum MusicSource: String, Codable, CaseIterable, Identifiable {
    /// LX 内部代号 tx
    case qq = "tx"
    /// LX 内部代号 wy
    case netease = "wy"
    /// 酷狗音乐（rawValue "kg" 与 RecommendationsService 槽键、
    /// 安卓 sourceKey 口径一致）
    case kugou = "kg"
    /// v140：汽水音乐（rawValue "qishui" 与安卓
    /// sourceKey 口径一致；旧存量歌曲同键复活）。
    case qishui = "qishui"
    /// v147：酷狗概念版（lite 身份，独立 token 槽）。
    case kugouLite = "kgl"
    /// v147：咪咕音乐。
    case migu = "mg"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qq: return "QQ音乐"
        case .netease: return "网易云音乐"
        case .kugou: return "酷狗音乐"
        case .qishui: return "汽水音乐"
        case .kugouLite: return "酷狗概念版"
        case .migu: return "咪咕音乐"
        }
    }
}

/// 音质档位。AUTO = 自动最高（安卓侧下载对话框里显示的“自动最高”）。
enum AudioQuality: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case standard = "standard"
    case exhigh = "exhigh"
    case dolby = "dolby"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "自动最高"
        case .standard: return "标准"
        case .exhigh: return "极高"
        case .dolby: return "杜比"
        }
    }

    /// 安卓侧下载音质回退顺序：[requested, EXHIGH, STANDARD]。
    /// 播放解析与下载解析共用这条回退链（见 AudioSourceResolver）。
    static func fallbackChain(for requested: AudioQuality) -> [AudioQuality] {
        var chain = [requested]
        for quality in [AudioQuality.exhigh, .standard] where quality != requested {
            chain.append(quality)
        }
        return chain
    }
}

/// 一首歌。`id` 是音源内唯一标识（QQ 为 songmid、网易为歌曲 id 的字符串形式）。
struct Song: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var title: String
    var artist: String
    var album: String?
    var source: MusicSource
    /// 时长（秒）。未知时为 0。
    var duration: TimeInterval
    var coverURL: URL?

    /// v138：封面实际加载地址。真机实证（12-15 00:20
    /// 截图）三家封面全不加载：网易 picUrl / QQ
    /// albumpic / 酷狗 img 上游多回 http:// 明文地址，
    /// ATS 只放行了 login.user.kugou.com 一域，AsyncImage
    /// 被系统静默挡下、只剩半透明占位。加载前统一把
    /// http 升 https（图床均支持 https），不扩大 ATS
    /// 例外；旧快照里已存的 http 地址也靠这里救回。
    var resolvedCoverURL: URL? {
        Self.normalizedCoverURL(coverURL)
    }

    static func normalizedCoverURL(_ url: URL?) -> URL? {
        guard let url else { return nil }
        guard url.scheme?.lowercased() == "http" else { return url }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "https"
        return components?.url ?? url
    }

    static func normalizedCoverURL(_ string: String?) -> URL? {
        guard let string else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return normalizedCoverURL(URL(string: trimmed))
    }
    var isVideo: Bool = false
    var isLocal: Bool = false
    /// QQ 的 mediaMid（搜索结果里的 `media_mid` / `strMediaMid`）。
    /// 取 QQ 播放地址（musicu.fcg UrlGetVkey）的文件名需要它：
    /// filename = prefix + songmid + mediaMid + "." + ext（smali 核实）。
    /// 网易歌曲没有这个字段，为 nil。
    var mediaMid: String? = nil
    /// v35（ITEM I）：QQ 歌曲的数字 id 与 type（搜索/DissInfo 条目的
    /// id/type 字段）——收藏写接口（PlaylistDetailWrite 的 v_songInfo）
    /// 要数字 songId + songType，而 Song.id 存的是 songmid，两者不同，
    /// 解析时顺手留下。旧数据解码为 nil，此时 QQ 收藏会明示缺 id。
    var qqNumericId: Int64? = nil
    var qqSongType: Int? = nil
    /// v83：酷狗歌曲的专辑 id 与 album_audio_id（mixsongid）——
    /// 取址三路（H5 网关 / 移动口 / Web 口）都要带 album_id，
    /// Web 口与歌词还要 album_audio_id。Song.id 本身存 FileHash
    /// （酷狗主键）。非酷狗来源 / 旧数据解码为 nil。
    var kugouAlbumID: String? = nil
    var kugouAlbumAudioID: String? = nil
    /// v83：酷狗音质链 hash（极高 HQFileHash / 无损 SQFileHash /
    /// Hi-Res ResFileHash）——取址按链自请求档位起向下逐个试，
    /// 缺了链就只剩 FileHash 一档。搜索解析时顺手留下；
    /// 非酷狗来源 / 旧数据解码为 nil。
    var kugouHQHash: String? = nil
    var kugouSQHash: String? = nil
    var kugouResHash: String? = nil
    /// v35（ITEM K）：显示用来源覆盖标签（如「网易云盘」）——云盘歌
    /// 本体仍是网易源（取址走网易正路），只在合并列表里把来源标成
    /// 网易云盘。nil 时按 source.displayName 显示。
    var sourceLabel: String? = nil
    /// v147：咪咕取址双键（contentId + copyrightId）。
    var miguContentId: String? = nil
    var miguCopyrightId: String? = nil

    /// v28：收藏时间（epoch 毫秒），首页合并收藏按它交错排序（新在前）。
    /// 取数对标安卓 FavoriteTimeKt：从条目及其包裹对象里按
    /// collect_time / collect_timestamp / collected_at / added_at /
    /// added_timestamp 顺序找第一个合法时间戳（秒级自动 ×1000，
    /// 合法窗口 [2000-01-01, 明天]）；拿不到为 nil，合并时按 0 处理、
    /// 以该平台列表自身顺序兜底。非收藏场景解析到也无妨，只在
    /// homeFeed 的合并排序里消费。
    var favoriteTime: Int64? = nil

    /// FavoriteTimeKt.favoriteTime 的逐项移植：dicts 按安卓 values 数组
    /// 的顺序（外层包裹在前），每个 dict 内按候选键序找；返回毫秒，0 = 无。
    static func extractFavoriteTime(from dicts: [[String: Any]]) -> Int64 {
        // v148：补酷狗系无下划线真字段 collecttime / addtime
        // （v92 设备实证）与 add_time，六平台共用同一判读。
        let keys = ["collect_time", "collecttime", "collect_timestamp",
                    "collected_at", "added_at", "added_timestamp",
                    "addtime", "add_time"]
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for dict in dicts {
            for key in keys {
                var value: Int64?
                if let number = dict[key] as? NSNumber { value = number.int64Value }
                else if let text = dict[key] as? String { value = Int64(text) }
                guard var v = value else { continue }
                if v >= 946_684_800, v < 4_102_444_801 { v *= 1000 }
                if v >= 946_684_800_000, v <= nowMs + 86_400_000 { return v }
            }
        }
        return 0
    }

    /// 下载/缓存用的安全文件名（去掉路径分隔符与控制字符）。
    /// 安卓侧下载保存到 Download/JuheMusic，文件名同样是“歌名 - 歌手”形式；
    /// iOS 侧保存到应用沙盒 Documents/JuheMusic，命名规则保持一致。
    var safeFileBaseName: String {
        let raw = "\(artist) - \(title)"
        let illegal = CharacterSet(charactersIn: "/\\?%*|\"<>:")
            .union(.controlCharacters)
            .union(.newlines)
        return raw.components(separatedBy: illegal)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
    }
}

/// 解析得到的可用音频源（对标安卓 AudioSource）。
struct AudioSource: Codable, Equatable {
    /// 播放/下载地址。`isFromCache` 为 true 时是本地 file:// 地址。
    var url: URL
    var md5: String?
    /// 音频格式，如 flac / mp3 / m4a（由下载时的格式检测填入）。
    var format: String?
    var quality: AudioQuality
    var isDolby: Bool
    /// 是否来自本地播放缓存。安卓侧 resolver 命中缓存时返回 cache:// URL，
    /// 下载侧要把它复制成 file:// 才能用（v3 缓存复制）；iOS 侧等价处理：
    /// 缓存命中直接返回本地文件 URL，不再走网络。
    var isFromCache: Bool
    var cacheKey: String?

    /// 只有 http(s) 地址才能交给下载器直接拉取；file:// 走本地复制分支。
    var isRemote: Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}


// v140：汽水已加回第四平台，旧「退役过滤」撤销——
// 存量 qishui 歌曲直接复活，不再被下载登记表/播放
// 队列迁移路滤掉。
enum LegacyMusicMigration {
    static func isRetiredSong(_ value: Any) -> Bool {
        false
    }
}
