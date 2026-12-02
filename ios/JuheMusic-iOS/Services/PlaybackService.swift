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
    /// v32（BUG 1）：最近一次取址/加载失败的显著错误。非 nil 时播放器处于
    /// 明确失败态（无 item 在播、进度归零、图标为播放态），播放页在标题
    /// 下方显著展示本文案，不再只有底部诊断小字；下一次 play() 开始时清掉。
    @Published private(set) var playbackError: String?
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
    /// v32（BUG 1）：播放代次。每次 play() 自增，resolve/歌词落地前校验 —
    /// 连点切歌时慢的那次不许覆盖新的（标题/音频/歌词串位的一半成因）。
    private var playGeneration = 0
    /// v113（V99-SPEC 2）：播放失败 2 秒自动跳歌的待发任务与
    /// 连续失败计数——play() 开头取消待发（手动操作优先）；
    /// 计数达队列长度（整圈都播不了）停调，防无限循环；
    /// item 成功 readyToPlay 时清零。
    private var autoSkipTask: Task<Void, Never>?
    private var autoSkipStreak = 0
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
    /// v32（BUG 1 重写）：v31 及之前的 catch 只复位 isLoading 就返回 —
    /// playQueue/next/previous 在调 play 前已把 currentSong 改成新歌，
    /// 旧 item 还在出声、进度照走、isPlaying 仍为 true，于是「标题是
    /// 新歌、声音是旧歌、图标显示暂停、进度乱跳」的假象全齐。现在：
    /// - 一进 play 就清空上一首的歌词（切歌/失败都不许留旧词）；
    /// - resolve 成功才换 item；被更新一次 play 取代的落地直接丢弃；
    /// - resolve 失败走 enterFailedState：停掉旧 item、进度归零、
    ///   isPlaying=false、playbackError 显著报错，状态完全自洽。
    func play(song: Song, startAt: TimeInterval = 0) async {
        playGeneration += 1
        let generation = playGeneration
        // v113：新一发播放作废待发的自动跳歌（手动切歌/
        // 点播优先，自动跳本身也经此路、代次校验兜底）。
        autoSkipTask?.cancel()
        isLoading = true
        playbackError = nil
        lyrics = .empty
        do {
            let session = sessionStore.session(for: song.source)
            let source = try await resolver.resolve(song: song, quality: .auto, session: session)
            guard generation == playGeneration else { return }
            currentQualityText = source.isFromCache
                ? "本地缓存"
                : Self.qualityText(for: source.quality)
            startItem(url: source.url, song: song, startAt: startAt)
            await loadLyrics(for: song, generation: generation)
        } catch {
            guard generation == playGeneration else { return }
            if error is CancellationError {
                isLoading = false
                return
            }
            enterFailedState(song: song, error: error)
        }
        if generation == playGeneration {
            isLoading = false
        }
    }

    /// v32（BUG 1）：取址失败的收敛态 — 旧 item 必须停掉，不许留
    /// 「新标题 + 旧声音」的半截状态。currentSong 保持调用方已设定的
    /// 目标歌（标题与失败提示对得上），但进度归零、图标回播放态、
    /// 歌词清空（LyricsView 显示「暂无歌词」）、错误显著展示。
    private func enterFailedState(song: Song, error: Error) {
        statusObservation?.invalidate()
        statusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        position = 0
        duration = song.duration
        lyrics = .empty
        currentQualityText = nil
        playbackError = Self.failureMessage(for: error)
        updateNowPlaying()
        persistProgress(force: true)
        // v113（V99-SPEC 2）：取址失败——先弹全局浮窗
        // （AppNotice，与登录成功同层），2 秒后自动切
        // 下一首（scheduleAutoSkip 内部门控整圈停调）。
        autoSkipStreak += 1
        if let message = playbackError {
            AppNotice.shared.show(message)
        }
        scheduleAutoSkip()
    }

    /// v113（V99-SPEC 2）：失败后 2 秒自动跳下一首。队列
    /// 不足 2 首、或连续失败已绕满整圈（每首都播不了）
    /// 时不调度；调度绑定当前 playGeneration，其间任何
    /// 新 play()（手动或自动）都会让本调度作废。
    private func scheduleAutoSkip() {
        autoSkipTask?.cancel()
        guard queue.count > 1, autoSkipStreak < queue.count
        else { return }
        let generation = playGeneration
        autoSkipTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled,
                  generation == self.playGeneration else { return }
            await self.next()
        }
    }

    /// 失败文案：优先用取址层刚写下的诊断行（带服务端 code 与具体
    /// 原因，如「条目 code=-110 未登录取不到地址」），没有再退回
    /// 错误自身描述。
    private static func failureMessage(for error: Error) -> String {
        let diagnostic = PlaybackDiagnosticCenter.shared.lastLine
        if !diagnostic.isEmpty { return diagnostic }
        if let sourceError = error as? SourceError {
            return sourceError.errorDescription ?? "播放失败，请重试"
        }
        return error.localizedDescription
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
            // v32（BUG 1）：失败态/无 item 时不许把 isPlaying 拨成 true —
            // 没东西可播还显示暂停图标，正是录像里的假象之一。恢复播放
            // 只能靠重新 play()（点行/上一曲/下一曲都会重新取址）。
            guard player.currentItem != nil, playbackError == nil else { return }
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

    /// 下载页删歌时调用（v41）：按文件名基名匹配（与下载文件名/
    /// 登记表同一把钥匙，登记歌与按文件名回解的本地歌都能对上）。
    /// - 删的正是当前歌曲：作废在途解析，从队列摘除同名条目，
    ///   有剩余就顺延播下一首（下标取模，与 next() 的环绕一致），
    ///   队列空了就停播并清空当前 item——不留指向已删文件的播放项。
    /// - 当前歌曲未被删：只把队列里的同名条目摘掉并同步快照。
    func handleDeletedDownload(baseName: String) async {
        let remaining = queue.filter { $0.safeFileBaseName != baseName }
        guard let current = currentSong,
              current.safeFileBaseName == baseName else {
            if remaining.count != queue.count {
                queue = remaining
                if let song = currentSong,
                   let idx = remaining.firstIndex(where: {
                       $0.id == song.id && $0.source == song.source
                   }) {
                    currentIndex = idx
                }
                persistProgress(force: true)
            }
            return
        }
        playGeneration += 1
        queue = remaining
        guard !remaining.isEmpty else {
            statusObservation?.invalidate()
            statusObservation = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            currentSong = nil
            currentIndex = 0
            isPlaying = false
            isLoading = false
            position = 0
            duration = 0
            lyrics = .empty
            playbackError = nil
            currentQualityText = nil
            queueStore.clear()
            updateNowPlaying()
            return
        }
        let nextIndex = currentIndex % remaining.count
        currentIndex = nextIndex
        currentSong = remaining[nextIndex]
        persistProgress(force: true)
        await play(song: remaining[nextIndex])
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
                    // v32（BUG 1）：item 加载失败同样进显著失败态（与
                    // 取址失败一致），不只写底部诊断小字。
                    self.playbackError =
                        "播放器错误（\(song.source.displayName)）：\(message)"
                    PlaybackDiagnosticCenter.shared.record(
                        "播放器错误（\(song.source.displayName)）：\(message)"
                    )
                    self.updateNowPlaying()
                    // v113（V99-SPEC 2）：item 加载失败同走
                    // 全局浮窗 + 2 秒自动跳歌（与取址失败
                    // enterFailedState 同口径）。
                    self.autoSkipStreak += 1
                    if let notice = self.playbackError {
                        AppNotice.shared.show(notice)
                    }
                    self.scheduleAutoSkip()
                }
                return
            }
            guard observed.status == .readyToPlay else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // v113：真播起来了——连续失败计数清零，
                // 自动跳歌的整圈停调重新计。
                self.autoSkipStreak = 0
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

    /// v32（BUG 1/2）：歌词落地前校验代次与当前歌 — 切歌后慢回来的
    /// 上一首歌词不许落到新歌头上（串歌的第二成因）。play() 入口已先
    /// 清空 lyrics，校验不过就保持空（显示「暂无歌词」）。
    private func loadLyrics(for song: Song, generation: Int) async {
        let loaded: ParsedLyrics
        if let local = LyricsService.loadLocalLyrics(for: song) {
            loaded = local
        } else {
            loaded = await LyricsService.fetchLyrics(for: song, using: api)
        }
        guard generation == playGeneration, currentSong == song else { return }
        lyrics = loaded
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
