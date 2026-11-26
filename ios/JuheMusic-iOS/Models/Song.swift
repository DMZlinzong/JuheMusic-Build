import Foundation

/// 音源。iOS v1 只做 QQ 与网易。
/// 汽水（QISHUI）后放：安卓侧下载后端只支持网易/QQ，汽水连下载入口都没有，iOS v1 不做。
enum MusicSource: String, Codable, CaseIterable, Identifiable {
    /// LX 内部代号 tx
    case qq = "tx"
    /// LX 内部代号 wy
    case netease = "wy"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qq: return "QQ音乐"
        case .netease: return "网易云音乐"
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
    var isVideo: Bool = false
    var isLocal: Bool = false
    /// QQ 的 mediaMid（搜索结果里的 `media_mid` / `strMediaMid`）。
    /// 取 QQ 播放地址（musicu.fcg UrlGetVkey）的文件名需要它：
    /// filename = prefix + songmid + mediaMid + "." + ext（smali 核实）。
    /// 网易歌曲没有这个字段，为 nil。
    var mediaMid: String? = nil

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
