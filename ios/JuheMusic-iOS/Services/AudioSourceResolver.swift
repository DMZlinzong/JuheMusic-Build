import Foundation

/// 音源解析器：复用播放侧解析链（安卓 v2 DownloadResolve 的思路）。
/// 解析顺序与安卓 AudioSourceResolver 一致：
/// 1. 缓存：本地已完整缓存的音频直接用（file://，不再走网络）；
/// 2. 播放解析：loadTrack（先 Song 版、失败再 id 版——iOS 侧 Song 与 id
///    是同一标识，退化为同一次调用 + 质量回退）；
/// 3. 离线回退：已下载到本地的文件（Documents/JuheMusic）可离线播；
/// 4. 全部失败时抛出最后一次的异常（不吞掉后造假成功）。
///
/// 音质回退：[requested, EXHIGH, STANDARD]（AudioQuality.fallbackChain）。
/// Dolby：AUTO / DOLBY 时先 allowDolby=true，失败再 allowDolby=false
///（安卓侧播放第一次尝试 allowDolby=true，第二次 false；下载侧此前恒 false
/// 是 v2 之前的问题之一，iOS 侧与播放侧一致）。
final class AudioSourceResolver {
    private let api: MusicSourceAPI
    private let cache: PlaybackCache

    init(api: MusicSourceAPI, cache: PlaybackCache = .shared) {
        self.api = api
        self.cache = cache
    }

    /// 解析一首歌的可用音频源。返回的 AudioSource 要么是 http(s) 远程地址，
    /// 要么是本地 file:// 地址（缓存命中 / 离线文件）。
    func resolve(
        song: Song,
        quality: AudioQuality,
        session: MusicSession?
    ) async throws -> AudioSource {
        // 1. 缓存：完整缓存命中直接用（对标安卓 completeSource 门）。
        if let cached = cache.completeSource(for: song, quality: quality) {
            return cached
        }

        // 2. 播放解析：Dolby 开/关 × 音质回退。
        // v149：汽水取址忽略 quality/dolby，6 次同参
        // 重试只会放大限流/整文件重下——只试一次，
        // 候选流切换在 SodaClient 内做。
        // v151：概念版同理——resolvePlayURL 忽略
        // dolby、auto/exhigh 同为 320→128 链，内部
        // 已走 auth→v5→legacy 全程 + 候选预检；外层
        // 6 次重走只会把失败拖成 6 倍时长才触发
        // 救援/跳歌。真值表：kgl 成功→回源；kgl
        // 失败→离线兜底或抛错（一次定音）。
        if song.source == .qishui
            || song.source == .kugouLite {
            do {
                return try await api.resolveURL(
                    song: song, quality: quality,
                    allowDolby: false, session: session)
            } catch {
                if error is CancellationError { throw error }
                if let offline = cache.downloadedFile(for: song) {
                    return offline
                }
                throw error
            }
        }
        let dolbyAttempts: [Bool]
        switch quality {
        case .auto, .dolby:
            dolbyAttempts = [true, false]
        case .standard, .exhigh:
            dolbyAttempts = [false]
        }
        var lastError: Error?
        for allowDolby in dolbyAttempts {
            for attemptQuality in AudioQuality.fallbackChain(for: quality) {
                do {
                    let source = try await api.resolveURL(
                        song: song, quality: attemptQuality,
                        allowDolby: allowDolby, session: session
                    )
                    // 只接受 http(s) 远程地址；缓存地址由第 1 步统一处理。
                    // v140：汽水加密歌解密回本地 file
                    // （isFromCache=true）须放行，否则播放/
                    // 下载两侧都跳过解密源、整曲播不了。
                    guard source.isRemote || source.isFromCache
                    else { continue }
                    return source
                } catch {
                    // 取消异常绝不吞掉（与安卓 DownloadResolve 一致）。
                    if error is CancellationError { throw error }
                    lastError = error
                    continue
                }
            }
        }

        // 3. 离线回退：已下载的同名音频文件（对标安卓 offlineAudio 回退）。
        if let offline = cache.downloadedFile(for: song) {
            return offline
        }

        // 4. 全部失败：抛出最后一次的异常，不造假成功。
        if let lastError {
            throw lastError
        }
        throw SourceError.noURLReturned
    }

}

/// 播放缓存：Caches/JuheMusicAudio，按“歌曲 id + 音质”分文件。
/// 只做“完整缓存”判定：文件存在且大小 > 0 才算命中（对标安卓
/// AudioCache.completeSource——只有完整缓存才用，半截文件不算）。
final class PlaybackCache {
    static let shared = PlaybackCache()

    let directory: URL

    init(directory: FileManager = .default) {
        let base = directory.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let folder = base.appendingPathComponent("JuheMusicAudio", isDirectory: true)
        try? directory.createDirectory(at: folder, withIntermediateDirectories: true)
        self.directory = folder
    }

    private func fileURL(for song: Song, quality: AudioQuality) -> URL {
        directory
            .appendingPathComponent("\(song.source.rawValue)-\(song.id)-\(quality.rawValue)")
            .appendingPathExtension("audio")
    }

    /// 完整缓存命中返回 file:// 的 AudioSource，否则返回 nil。
    func completeSource(for song: Song, quality: AudioQuality) -> AudioSource? {
        let url = fileURL(for: song, quality: quality)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int64, size > 0 else {
            return nil
        }
        return AudioSource(
            url: url, md5: nil, format: nil, quality: quality,
            isDolby: quality == .dolby, isFromCache: true,
            cacheKey: "\(song.source.rawValue)-\(song.id)-\(quality.rawValue)"
        )
    }

    /// v126：老版本下载时复制进播放缓存的重复音频，一次性清掉。
    /// UserDefaults 标记防重复执行；只删缓存目录
    /// Caches/JuheMusicAudio，不动 Documents 下载目录。
    /// 清理失败（目录枚举失败）不置位，下次启动重试。
    func purgeLegacyDuplicatesOnce() {
        let key = "JuheMusic.PlaybackCache.legacyDownloadDuplicatesPurged.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// v126：播放缓存上限 10 MB（用户 2026-12-07 拍板）。
    static let maxCacheBytes: Int64 = 10 * 1024 * 1024

    /// 超限时按修改时间最旧先删，直到回落上限以内。
    /// 只动播放缓存目录，不触碰下载目录正式文件。
    func enforceCacheLimit() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        )) ?? []
        var entries: [(url: URL, size: Int64, date: Date)] = urls.map { url in
            let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey]
            )
            return (
                url,
                Int64(values?.fileSize ?? 0),
                values?.contentModificationDate ?? .distantPast
            )
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > Self.maxCacheBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > Self.maxCacheBytes {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
    }

    /// 离线文件：Documents/JuheMusic 下的同名已下载音频（任意后缀）。
    func downloadedFile(for song: Song) -> AudioSource? {
        let folder = DownloadService.downloadsDirectory
        let baseName = song.safeFileBaseName
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        // v149：只认音频扩展名，.lrc/.jpg 不当音频源。
        let audioExts: Set<String> = [
            "m4a", "mp3", "flac", "aac", "wav", "ogg", "mp4",
        ]
        for url in files
        where url.deletingPathExtension().lastPathComponent
                == baseName
            && audioExts.contains(
                url.pathExtension.lowercased()) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int64, size > 0 else { continue }
            return AudioSource(
                url: url, md5: nil,
                format: url.pathExtension.isEmpty ? nil : url.pathExtension,
                quality: .auto, isDolby: false, isFromCache: true,
                cacheKey: "downloaded-\(song.source.rawValue)-\(song.id)"
            )
        }
        return nil
    }
}
