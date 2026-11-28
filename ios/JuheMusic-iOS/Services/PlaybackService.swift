import AVFoundation
import Combine
import Foundation
import MediaPlayer

/// 播放诊断中转（v22）：取址层（MusicSourceAPI.resolveURL）与播放器层把每次
/// 播放尝试的结果写一行进来，PlaybackService 订阅后发布到 lastDiagnostic，
/// 播放页底部小字展示。解决 v21 之前「播不了但全程静默、用户只能报没反应」：
/// 一行里带音源、服务端 code、是否取到地址、host、播放器错误，截图即可定位。
final class PlaybackDiagnosticCenter {
    static let shared = PlaybackDiagnosticCenter()
    private(set) var lastLine: String = ""
    var onUpdate: ((String) -> Void)?

    func record(_ line: String) {
        lastLine = line
        onUpdate?(line)
    }
}

/// 播放服务：AVPlayer 封装 + 播放队列 + 续播恢复 + 锁屏/控制中心。
/// 对标安卓 MusicService（MediaSessionService）+ PlayerController：
/// - 播放/暂停/上一曲/下一曲/进度条；
/// - 后台播放：AVAudioSession .playback + Info.plist UIBackgroundModes=audio，
///   并在 Xcode 工程里开启 Background Modes → Audio（见 README）；
/// - 续播：打开 App 时读 QueueStore 的快照恢复队列与进度（与安卓 AppResume
///   同款语义：每进程只恢复一次、队列为空不播、已在播放不重复触发、
///   恢复失败只记日志不影响启动），恢复时 play=true 从上次位置开始播；
/// - 方向盘切歌、开机自动播放是安卓/车机专属，iOS 没有，不做。
@MainActor
final class PlaybackService: NSObject, ObservableObject {
    @Published private(set) var queue: [Song] = []
    @Published private(set) var currentIndex: Int = 0
    @Published private(set) var currentSong: Song?
    @Published private(set) var isPlaying = false
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var lyrics: ParsedLyrics = .empty
    @Published private(set) var isLoading = false
    /// v22：最近一次播放尝试的诊断行（取址结果 / 播放器错误），播放页小字展示。
    @Published private(set) var lastDiagnostic: String?
    /// v22：当前歌曲实际命中的音质文案（进度条中间的质量标签用，如「极高音质」）。
    @Published private(set) var currentQualityText: String?

    private let player = AVPlayer()
    private let resolver: AudioSourceResolver
    private let api: MusicSourceAPI
    private let sessionStore: SessionStore
    private let queueStore: QueueStore

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var endObservation: NSObjectProtocol?
    private var lastSavedPosition: TimeInterval = 0
    private var restoredOnce = false
    private var pendingSeek: TimeInterval?
    private var cancellables = Set<AnyCancellable>()

    init(
        resolver: AudioSourceResolver,
        api: MusicSourceAPI,
        sessionStore: SessionStore = .shared,
        queueStore: QueueStore = .shared
    ) {
        self.resolver = resolver
        self.api = api
        self.sessionStore = sessionStore
        self.queueStore = queueStore
        super.init()
        PlaybackDiagnosticCenter.shared.onUpdate = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.lastDiagnostic = line
            }
        }
        configureAudioSession()
        configureRemoteCommands()
        configureObservers()
        configureInterruptionHandling()
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObservation {
            NotificationCenter.default.removeObserver(endObservation)
        }
    }

    // MARK: - 续播恢复（打开 App 继续上次播放）

    /// 启动时恢复一次：读快照 → 恢复队列 → 从上次进度续播。
    /// 每进程只执行一次；快照为空、队列为空时什么都不做。
    func restoreFromSnapshotIfNeeded() async {
        guard !restoredOnce else { return }
        restoredOnce = true
        guard let snapshot = queueStore.load(), !snapshot.isEmpty else { return }
        guard let song = snapshot.currentSong else { return }
        queue = snapshot.items
        currentIndex = snapshot.currentIndex
        currentSong = song
        await play(song: song, startAt: snapshot.positionSeconds)
    }

    // MARK: - 播放控制

    /// 播一首歌（解析地址后播放）。`startAt` 为续播进度。
    func play(song: Song, startAt: TimeInterval = 0) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let session = sessionStore.session(for: song.source)
            let source = try await resolver.resolve(song: song, quality: .auto, session: session)
            await MainActor.run {
                self.currentQualityText = source.isFromCache
                    ? "本地缓存"
                    : Self.qualityText(for: source.quality)
                self.startItem(url: source.url, song: song, startAt: startAt)
            }
            await loadLyrics(for: song)
        } catch {
            // 解析失败：不崩溃、不自动跳歌，只停在当前状态；
            // 调用方（播放页）按 error 显示原因。
            isLoading = false
        }
    }

    /// 播一个队列，从指定下标开始。
    func playQueue(_ songs: [Song], startingAt index: Int) async {
        guard songs.indices.contains(index) else { return }
        queue = songs
        currentIndex = index
        currentSong = songs[index]
        persistProgress(force: true)
        await play(song: songs[index])
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
            updateNowPlaying()
            persistProgress(force: true)
        } else {
            player.play()
            isPlaying = true
            updateNowPlaying()
        }
    }

    func next() async {
        guard !queue.isEmpty else { return }
        let nextIndex = (currentIndex + 1) % queue.count
        currentIndex = nextIndex
        currentSong = queue[nextIndex]
        persistProgress(force: true)
        await play(song: queue[nextIndex])
    }

    func previous() async {
        guard !queue.isEmpty else { return }
        // 进度超过 3 秒先回到开头（与主流播放器一致），否则切上一曲。
        if position > 3 {
            seek(to: 0)
            return
        }
        let prevIndex = (currentIndex - 1 + queue.count) % queue.count
        currentIndex = prevIndex
        currentSong = queue[prevIndex]
        persistProgress(force: true)
        await play(song: queue[prevIndex])
    }

    func seek(to seconds: TimeInterval) {
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: time)
        position = max(0, seconds)
        updateNowPlayingElapsedTime()
        persistProgress(force: false)
    }

    /// App 进后台 / 退出前调用：立即写一次快照。
    func persistProgress(force: Bool) {
        guard let song = currentSong, !queue.isEmpty else { return }
        if force {
            queueStore.flush(items: queue, currentIndex: currentIndex, positionSeconds: position)
            lastSavedPosition = position
        } else {
            // 节流：进度变化超过 5 秒才记一次（timeObserver 每 0.5 秒回调，
            // 不加节流会每 0.5 秒写一次文件）。
            guard abs(position - lastSavedPosition) >= 5 else { return }
            queueStore.record(items: queue, currentIndex: currentIndex, positionSeconds: position)
            lastSavedPosition = position
        }
        _ = song
    }

    // MARK: - 内部

    private func startItem(url: URL, song: Song, startAt: TimeInterval) {
        let item = AVPlayerItem(url: url)
        pendingSeek = startAt > 0 ? startAt : nil
        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard let self else { return }
            // v22：item 加载失败（地址失效 / ATS / 格式不支持等）以前无人处理，
            // 界面停在假播放态还不报错。现在写诊断行并复位播放态。
            if observed.status == .failed {
                let message = observed.error?.localizedDescription ?? "未知播放错误"
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPlaying = false
                    PlaybackDiagnosticCenter.shared.record(
                        "播放器错误（\(song.source.displayName)）：\(message)"
                    )
                    self.updateNowPlaying()
                }
                return
            }
            guard observed.status == .readyToPlay else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let seek = self.pendingSeek {
                    self.pendingSeek = nil
                    self.player.seek(to: CMTime(seconds: seek, preferredTimescale: 600))
                    self.position = seek
                }
                self.player.play()
                self.isPlaying = true
                self.duration = item.asset.duration.seconds.isFinite
                    ? item.asset.duration.seconds : song.duration
                self.updateNowPlaying()
            }
        }
        player.replaceCurrentItem(with: item)
        duration = song.duration
        position = startAt
        updateNowPlaying()
    }

    /// 进度条中间的质量标签文案（网易云官方样式：标准音质 / 极高音质…）。
    private static func qualityText(for quality: AudioQuality) -> String {
        switch quality {
        case .standard: return "标准音质"
        case .exhigh: return "极高音质"
        case .dolby: return "杜比音质"
        case .auto: return "自动最高"
        }
    }

    private func loadLyrics(for song: Song) async {
        if let local = LyricsService.loadLocalLyrics(for: song) {
            lyrics = local
            return
        }
        lyrics = await LyricsService.fetchLyrics(for: song, using: api)
    }

    private func configureAudioSession() {
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .default, options: [])
            try audioSession.setActive(true)
        } catch {
            // 音频会话配不上不致命：前台播放仍可工作，后台播放会受影响，
            // 见 README §Background Modes。
            print("[Playback] 音频会话配置失败：\(error.localizedDescription)")
        }
    }

    private func configureObservers() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.position = time.seconds
                if let duration = self.player.currentItem?.duration.seconds,
                   duration.isFinite {
                    self.duration = duration
                }
                self.updateNowPlayingElapsedTime()
                self.persistProgress(force: false)
            }
        }
        endObservation = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.next()
            }
        }
    }

    private func configureInterruptionHandling() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .began {
                    if self.isPlaying {
                        self.player.pause()
                        self.isPlaying = false
                        self.updateNowPlaying()
                    }
                } else if type == .ended {
                    let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if options.contains(.shouldResume) {
                        self.player.play()
                        self.isPlaying = true
                        self.updateNowPlaying()
                    }
                }
            }
        }
    }

    // MARK: - 锁屏 / 控制中心（Now Playing）

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, !self.isPlaying else { return }
                self.togglePlayPause()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.togglePlayPause()
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in await self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in await self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self,
                  let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                self?.seek(to: positionEvent.positionTime)
            }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let song = currentSong else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyAlbumTitle: song.album ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let coverURL = song.coverURL {
            Task {
                if let (data, _) = try? await URLSession.shared.data(from: coverURL),
                   let image = UIImage(data: data) {
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    await MainActor.run {
                        var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                        updated[MPMediaItemPropertyArtwork] = artwork
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
                    }
                }
            }
        }
        _ = info
    }

    private func updateNowPlayingElapsedTime() {
        guard currentSong != nil else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
