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
                    guard source.isRemote else { continue }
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

    /// 把已下载的音频文件同步一份进播放缓存（供 DownloadService 调用；
    /// 播放过的歌下次不用再走网络取链接，与安卓 v3“缓存复制”的思路一致）。
    func storeDownloadedFile(_ fileURL: URL, for song: Song, quality: AudioQuality) {
        cache.storeDownloadedFile(fileURL, for: song, quality: quality)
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

    /// 把已下载的音频文件拷一份进缓存（播放过的歌下次不用再走网络取链接，
    /// 与安卓 v3“缓存复制”的思路一致：下载时复用播放缓存，播放时复用下载文件）。
    func storeDownloadedFile(_ sourceURL: URL, for song: Song, quality: AudioQuality) {
        let target = fileURL(for: song, quality: quality)
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.copyItem(at: sourceURL, to: target)
    }

    /// 离线文件：Documents/JuheMusic 下的同名已下载音频（任意后缀）。
    func downloadedFile(for song: Song) -> AudioSource? {
        let folder = DownloadService.downloadsDirectory
        let baseName = song.safeFileBaseName
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        for url in files where url.deletingPathExtension().lastPathComponent == baseName {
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
