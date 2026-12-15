import Foundation

/// 文件大小读取（DownloadsView / SettingsView 共用）。
/// 注意：`try? url.resourceValues(...).fileSize` 的结果是 `Int??`，
/// 直接 flatMap 转 Int64 编译不过，这里用 guard 一次拆干净。
enum FileSizeHelper {
    static func size(of url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return 0 }
        return Int64(size)
    }

    static func sizeOfFile(atPath path: String) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int64 else { return 0 }
        return size
    }
}

/// 下载失败（不含任何账号与 token，只含可显示的原因）。
enum DownloadError: LocalizedError {
    case emptySelection
    case noAudioURL
    case fileWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptySelection: return "请至少选择一项下载内容"
        case .noAudioURL: return "未取到音频地址"
        case .fileWriteFailed(let what): return "写文件失败：\(what)"
        }
    }
}

/// 一次下载的结果：下好的文件 + 没下成的元素与原因。
/// 封面/歌词失败不拖垮整次下载（安卓侧封面/歌词是下载流程的最后两步，
/// 失败也应让用户拿到音频）；只有音频本身失败才算整次失败。
struct DownloadResult {
    var files: [DownloadedFile]
    var failedElements: [(element: DownloadElement, reason: String)]
}

/// 下载服务：按用户勾选的内容分开写文件（音频 / 封面 / 歌词，默认只勾音频）。
/// 对标安卓 SongDownloadEngine.download 的流程：
/// resolve → AudioSource → fetch →（MD5 校验）→ 格式检测 → 封面/歌词 → 存文件。
/// iOS 侧的差异（已注明）：
/// - MD5 校验未实现：CryptoKit 没有 MD5，需 CommonCrypto 或自研实现，
///   v1 先不做，见 README §已知限制；下载完整性由 URLSession 的传输层保证。
/// - 无 WorkManager：没有“KEEP 冻结旧失败任务”的陷阱（安卓 v4 的教训），
///   失败随时可重试；同一首歌重复点下载时，正在进行的任务直接复用，
///   不另起一个（任务 key 与安卓侧一致：song-download-<来源>-<歌曲 id>-<owner>）。
/// - 保存位置：应用沙盒 Documents/JuheMusic（iOS 应用只能写沙盒，
///   对标安卓 Download/JuheMusic），用户可在“文件”App 里找到。
final class DownloadService: ObservableObject {
    /// 下载目录：Documents/JuheMusic（同名封面/歌词与音频放一起）。
    static let downloadsDirectory: URL = {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let folder = base.appendingPathComponent("JuheMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    @Published private(set) var states: [String: DownloadState] = [:]

    private let resolver: AudioSourceResolver
    private let api: MusicSourceAPI
    private let sessionStore: SessionStore

    /// 正在进行的任务（key → Task），用于去重。
    private var runningTasks: [String: Task<DownloadResult, Error>] = [:]
    private let lock = NSLock()

    init(
        resolver: AudioSourceResolver,
        api: MusicSourceAPI,
        sessionStore: SessionStore = .shared
    ) {
        self.resolver = resolver
        self.api = api
        self.sessionStore = sessionStore
    }

    /// 任务 key（与安卓侧 unique work key 同构）。
    func taskKey(for song: Song) -> String {
        let owner = sessionStore.session(for: song.source)?.ownerKey ?? ""
        return "song-download-\(song.source.rawValue)-\(song.id)-\(owner)"
    }

    func state(for song: Song) -> DownloadState {
        states[taskKey(for: song)] ?? .idle
    }

    /// 下载一首歌。`selection` 决定写哪几个文件；默认只写音频。
    /// 重复调用同一首歌时复用正在进行的任务，不另起下载。
    func download(
        song: Song,
        quality: AudioQuality = .auto,
        selection: DownloadSelection = .audioOnly
    ) async throws -> DownloadResult {
        guard !selection.isEmpty else { throw DownloadError.emptySelection }
        let key = taskKey(for: song)

        lock.lock()
        if let running = runningTasks[key] {
            lock.unlock()
            return try await running.value
        }
        let task = Task<DownloadResult, Error> { [weak self] in
            guard let self else { throw DownloadError.noAudioURL }
            return try await self.runDownload(song: song, quality: quality, selection: selection, key: key)
        }
        runningTasks[key] = task
        lock.unlock()

        do {
            let result = try await task.value
            lock.lock(); runningTasks[key] = nil; lock.unlock()
            return result
        } catch {
            lock.lock(); runningTasks[key] = nil; lock.unlock()
            throw error
        }
    }

    private func runDownload(
        song: Song, quality: AudioQuality, selection: DownloadSelection, key: String
    ) async throws -> DownloadResult {
        await setState(.resolving, for: key)
        var files: [DownloadedFile] = []
        var failures: [(DownloadElement, String)] = []
        let session = sessionStore.session(for: song.source)

        // 音频：走与播放同一条解析链（安卓 v2 的修复：下载先走播放侧解析）。
        if selection.audio {
            do {
                let source = try await resolver.resolve(song: song, quality: quality, session: session)
                let baseName = song.safeFileBaseName
                let ext = source.format ?? source.url.pathExtension
                let fileName = ext.isEmpty ? baseName : "\(baseName).\(ext)"
                let destination = Self.downloadsDirectory.appendingPathComponent(fileName)
                if source.isFromCache {
                    // 缓存命中：本地复制（对标安卓 v3 的缓存复制）。
                    // v149：重下同曲先删目标，免 copyItem
                    // 因文件已存在必挂（汽水加密歌必走此路）。
                    if source.url != destination {
                        try? FileManager.default
                            .removeItem(at: destination)
                        try FileManager.default.copyItem(
                            at: source.url, to: destination)
                    }
                } else {
                    await setState(.downloading(progress: 0), for: key)
                    try await FileDownloader.download(
                        from: source.url, to: destination,
                        progress: { [weak self] progress in
                            Task { await self?.setState(.downloading(progress: progress), for: key) }
                        }
                    )
                }
                let size = FileSizeHelper.sizeOfFile(atPath: destination.path)
                files.append(DownloadedFile(element: .audio, fileName: fileName, url: destination, sizeBytes: size))
                // v38（ITEM R1）：把歌曲元数据按文件名基名登记，
                // 下载页据此显示标题/歌手并可点播（只靠文件名
                // 「歌手 - 歌名」反解是兜底，登记表是正路）。
                Self.registerDownloadedSong(song)
                // v126：下载成功后不再把音频完整复制进播放缓存
                // （一首下载占两份）。离线播放由 PlaybackCache
                // .downloadedFile(for:) 直读下载目录，音质不变。
            } catch {
                await setState(.failed(message: (error as? SourceError)?.displayMessage ?? error.localizedDescription), for: key)
                throw error
            }
        }

        // 封面：与音频同名，扩展名按内容定（默认 jpg）。
        if selection.cover {
            do {
                guard let coverURL = song.resolvedCoverURL else {
                    throw DownloadError.fileWriteFailed("这首歌没有封面地址")
                }
                let destination = Self.downloadsDirectory
                    .appendingPathComponent(song.safeFileBaseName)
                    .appendingPathExtension("jpg")
                try await FileDownloader.download(from: coverURL, to: destination, progress: { _ in })
                let size = FileSizeHelper.sizeOfFile(atPath: destination.path)
                files.append(DownloadedFile(element: .cover, fileName: destination.lastPathComponent, url: destination, sizeBytes: size))
            } catch {
                failures.append((.cover, error.localizedDescription))
            }
        }

        // 歌词：取 LRC 文本写成同名 .lrc。
        if selection.lyrics {
            do {
                let parsed = await LyricsService.fetchLyrics(for: song, using: api)
                guard !parsed.lines.isEmpty else {
                    throw DownloadError.fileWriteFailed("这首歌没有歌词")
                }
                let destination = Self.downloadsDirectory
                    .appendingPathComponent(song.safeFileBaseName)
                    .appendingPathExtension("lrc")
                let text = LyricsService.serialize(parsed)
                try text.write(to: destination, atomically: true, encoding: .utf8)
                let size = FileSizeHelper.sizeOfFile(atPath: destination.path)
                files.append(DownloadedFile(element: .lyrics, fileName: destination.lastPathComponent, url: destination, sizeBytes: size))
            } catch {
                failures.append((.lyrics, error.localizedDescription))
            }
        }

        await setState(.done, for: key)
        return DownloadResult(files: files, failedElements: failures)
    }

    // MARK: - 下载登记表（v38 ITEM R1）

    /// 登记表文件：下载目录内的 downloads-index.json（safeFileBaseName
    /// → Song 的 JSON 字典）。它本身不是下载内容，枚举时必须跳过。
    static let registryFileName = "downloads-index.json"

    private static var registryURL: URL {
        downloadsDirectory.appendingPathComponent(registryFileName)
    }

    private static func loadRegistry() -> [String: Song] {
        guard let data = try? Data(contentsOf: registryURL) else { return [:] }
        let decoder = JSONDecoder()
        if let registry = try? decoder.decode([String: Song].self, from: data) { return registry }
        guard let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        let kept = saved.filter { !LegacyMusicMigration.isRetiredSong($0.value) }
        guard let migrated = try? JSONSerialization.data(withJSONObject: kept) else { return [:] }
        return (try? decoder.decode([String: Song].self, from: migrated)) ?? [:]
    }

    /// 下载成功时登记（键 = 文件名基名，与同名封面/歌词共享一首歌）。
    static func registerDownloadedSong(_ song: Song) {
        var registry = loadRegistry()
        registry[song.safeFileBaseName] = song
        guard let data = try? JSONEncoder().encode(registry) else { return }
        try? data.write(to: registryURL, options: .atomic)
    }

    /// 按文件基名查登记的歌曲（下载页显示与点播用）。
    static func registeredSong(forFileBaseName baseName: String) -> Song? {
        loadRegistry()[baseName]
    }

    /// 从登记表摘掉一首（删空时直接删索引文件，loadRegistry 自然返回空）。
    private static func unregisterDownloadedSong(baseName: String) {
        var registry = loadRegistry()
        guard registry.removeValue(forKey: baseName) != nil else { return }
        if registry.isEmpty {
            try? FileManager.default.removeItem(at: registryURL)
        } else if let data = try? JSONEncoder().encode(registry) {
            try? data.write(to: registryURL, options: .atomic)
        }
    }

    // MARK: - 删除（v41）

    /// 删除一首歌的全部本地文件：音频 + 同名封面/歌词（凡文件名基名
    /// 相同者一并删），并摘掉下载登记。文件不存在不报错。
    /// 返回实际删掉的文件数。
    @discardableResult
    func deleteDownload(baseName: String) -> Int {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: Self.downloadsDirectory, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        var removed = 0
        for url in urls where url.lastPathComponent != Self.registryFileName
            && url.deletingPathExtension().lastPathComponent == baseName {
            if (try? FileManager.default.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        Self.unregisterDownloadedSong(baseName: baseName)
        return removed
    }

    /// 全部删除：清掉下载目录内所有下载文件，登记表整体删除。
    func deleteAllDownloads() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: Self.downloadsDirectory, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for url in urls where url.lastPathComponent != Self.registryFileName {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: Self.registryURL)
    }

    /// 已下载的文件列表（下载页展示用）。
    func downloadedFiles() -> [DownloadedFile] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: Self.downloadsDirectory, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.filter { $0.lastPathComponent != Self.registryFileName }
            .compactMap { url in
            let element: DownloadElement
            switch url.pathExtension.lowercased() {
            case "lrc": element = .lyrics
            case "jpg", "jpeg", "png": element = .cover
            default: element = .audio
            }
            let size = FileSizeHelper.size(of: url)
            return DownloadedFile(element: element, fileName: url.lastPathComponent, url: url, sizeBytes: size)
        }.sorted { $0.fileName < $1.fileName }
    }

    @MainActor
    private func setState(_ state: DownloadState, for key: String) {
        states[key] = state
    }
}

/// 带进度的文件下载器（URLSessionDownloadDelegate）。
/// 用 continuation 把 delegate 回调桥成 async/await；任务取消时取消下载任务。
private final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let progressHandler: (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?

    private init(destination: URL, progressHandler: @escaping (Double) -> Void) {
        self.destination = destination
        self.progressHandler = progressHandler
    }

    static func download(
        from url: URL, to destination: URL,
        progress: @escaping (Double) -> Void
    ) async throws {
        let downloader = FileDownloader(destination: destination, progressHandler: progress)
        let session = URLSession(
            configuration: .default, delegate: downloader, delegateQueue: nil
        )
        // 目标已存在先删掉，避免 moveItem 失败。
        try? FileManager.default.removeItem(at: destination)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                downloader.continuation = continuation
                let task = session.downloadTask(with: url)
                downloader.task = task
                task.resume()
            }
        } onCancel: {
            downloader.task?.cancel()
        }
        session.finishTasksAndInvalidate()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progressHandler(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // v149：403/404 错误页不存成音频报成功。
        if let http = downloadTask.response
            as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            continuation?.resume(throwing: DownloadError
                .fileWriteFailed(
                    "下载失败（HTTP \(http.statusCode)）"))
            continuation = nil
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            continuation?.resume()
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}
