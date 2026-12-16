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

/// v114：播放模式——顺序 / 随机两态，由 PlaybackService
/// 统一持有（播放卡片与播放页两处按钮同源同状态），
/// UserDefaults 持久化，重启保持上次模式。上一曲仍按
/// 队列序位。
/// v139：增加单曲循环第三态（用户 2026-12-15 要求），
/// 按钮三态轮转 顺序 → 随机 → 单曲循环 → 顺序。
/// 真值表（模式 × 事件 → 动作，逐行核对）：
///   顺序     × 自然播完 → 队列下一首（环绕）
///   随机     × 自然播完 → 随机抽一首（避开当前，队列
///                          只剩一首时即它自己）
///   单曲循环 × 自然播完 → 重播当前歌（不跳下一首，
///                          重新取址防地址过期）
///   顺序     × 手动下一曲/锁屏下一曲 → 队列下一首
///   随机     × 手动下一曲/锁屏下一曲 → 随机抽一首
///   单曲循环 × 手动下一曲/锁屏下一曲 → 队列下一首
///                          （手动切歌照常，不困在本首）
///   单曲循环 × 播放失败自动跳歌 → 队列下一首（next()
///                          一条路；播不了的歌不无限重播，
///                          整圈停调守卫照旧）
/// 落点：自然播完走 handleTrackEnded()（单曲循环在此
/// 分流重播）；手动/锁屏/失败跳歌共用 next()，其内
/// 单曲循环按顺序选下一首。
enum PlayMode: String {
    case sequential
    case shuffle
    case repeatOne

    /// 模式按钮图标（迷你卡 / 播放页共用一处定义）。
    var iconName: String {
        switch self {
        case .sequential: return "arrow.right"
        case .shuffle: return "shuffle"
        case .repeatOne: return "repeat.1"
        }
    }

    /// 模式文案（切换浮窗提示 / 无障碍标签共用）。
    var displayName: String {
        switch self {
        case .sequential: return "顺序播放"
        case .shuffle: return "随机播放"
        case .repeatOne: return "单曲循环"
        }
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
    /// v114/v139：当前播放模式（顺序/随机/单曲循环）。
    /// 两处切换按钮
    /// （底部播放卡片、播放页控制行）都读它、都调
    /// togglePlayMode()，天然同源同状态。
    @Published private(set) var playMode: PlayMode = .sequential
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
    /// v114：播放中途失败（AVPlayerItemFailedToPlayToEndTime）
    /// 观察者——已开播后地址过期/断流的失败路，deinit 摘除。
    private var endFailureObservation: NSObjectProtocol?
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
    /// v114：失败汇合去重——已记过失败的 playGeneration。
    /// 同一首歌的一次失败可能同时惊动 item.failed 与
    /// 中途失败两路观察者，同代次只记一次（一次浮窗、
    /// 一次计数、一次调度），防双弹双跳。
    private var failureNotedGeneration = 0
    /// v151：概念版候选重试记账——同一 playGeneration
    /// 内 item 加载失败先按 KugouLiteClient 候选序
    /// 换下一候选（backupUrl 等）重试，至多 3 次；
    /// 候选尽/非概念版才走失败汇合（浮窗+救援+跳歌）。
    /// 新一发 play 代次变化即重置计数。
    private var candidateRetryGeneration = 0
    private var candidateRetryCount = 0
    /// v149 跨平台严格兜底（用户主聊天定版）：
    /// 无法播放先切下一首正常播、不卡等搜索；后台
    /// 严格按歌名+歌手+版本在其他五平台找可播版；
    /// 找到排队，当前歌播完紧接着播救援版，再回
    /// 正常队列；无严格匹配放弃提示、不串版本；
    /// 连续多首按失败顺序排队、不乱序不重复。
    /// 真值表：
    /// | 情形 | 动作 |
    /// | 失败且有下一首 | 立即 2 秒跳下一首，后台搜 |
    /// | 搜到严格可播 | 插到当前歌之后（已有救援
    ///   之后），播完紧接着播，标明平台 |
    /// | 无严格匹配/全不可播 | 提示无可播版本，不串 |
    /// | 救援版也失败 | 不再二次救援，正常跳歌 |
    /// | 队列只剩失败歌 | 搜到直接播救援版 |
    /// | 随机/单曲循环 | 救援在下一位时自然播完
    ///   优先救援，不被随机/循环吞掉 |
    private var rescueInFlight: Set<String> = []
    private var rescueQueuedKeys: Set<String> = []
    private var rescueCandidateKeys: Set<String> = []
    private var rescueChain: Task<Void, Never>?
    /// v114：播放模式持久化键（存 PlayMode.rawValue）。
    private static let playModeDefaultsKey = "playback.playMode"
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
        // v114：恢复上次播放模式（UserDefaults；无存值
        // 回顺序）。赶在续播恢复（App .task）之前落位，
        // 恢复播放后的推进即按上次模式。
        playMode = Self.loadPlayMode()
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
        if let endFailureObservation {
            NotificationCenter.default.removeObserver(endFailureObservation)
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
        // v114（紧急修复）：先摘句柄再取消——保证被取消
        // 的永远是「待发」任务。旧写法直接 cancel 存储
        // 句柄：自动跳歌任务本体经 next() 调本函数时，
        // 句柄指的正是正在执行的它自己，自取消会让下面
        // resolve 的网络 await 抛 CancellationError、
        // 自动推进到的歌静默不起播（见 V114-NOTES 根因）。
        let pendingSkip = autoSkipTask
        autoSkipTask = nil
        pendingSkip?.cancel()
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
            startItem(
                url: source.url, song: song, startAt: startAt,
                generation: generation)
            await loadLyrics(for: song, generation: generation)
        } catch {
            guard generation == playGeneration else { return }
            // v114（紧急修复）：代次未变时 CancellationError
            // 也按失败收敛，不再静默返回。旧实现在此 return
            // 会留下「无 item、无错误文案、不出声」的僵尸
            // 态——自动跳歌自取消毒化的最终落点正是这里。
            // 被新一发取代的旧发已由上方代次守卫拦下，走
            // 到这里的取消只可能是污染性的，按取址失败
            // 同路收敛（浮窗 + 跳歌，整圈停调兜底防循环）。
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
        // v114：改为走统一汇合点 noteFailureAndScheduleSkip
        //（三路同口径同守卫，见其注释）。
        if let message = playbackError {
            noteFailureAndScheduleSkip(message: message)
        }
    }

    /// v114：三路播放失败的统一汇合点——取址抛错
    /// （play() catch → enterFailedState）、item 加载失败
    /// （status .failed 观察者）、播放中途失败
    /// （AVPlayerItemFailedToPlayToEndTime 观察者）都从这
    /// 里过：连续失败计数 +1、AppNotice 全局浮窗、
    /// scheduleAutoSkip 调度 2 秒跳歌。同口径同守卫：
    /// 同一代次只记一次（failureNotedGeneration 去重，
    /// 防两路观察者对同一 item 双记）；整圈停调与代次
    /// 绑定在 scheduleAutoSkip 内；readyToPlay 清零计数
    /// 在 startItem 观察者内。
    private func noteFailureAndScheduleSkip(message: String) {
        guard failureNotedGeneration != playGeneration else { return }
        failureNotedGeneration = playGeneration
        autoSkipStreak += 1
        AppNotice.shared.show(message)
        // v149：先跳下一首（不卡等搜索），同时后台
        // 严格跨平台救援排队。
        if let song = currentSong {
            scheduleCrossPlatformRescue(for: song)
        }
        scheduleAutoSkip()
    }

    private static func rescueKey(_ song: Song) -> String {
        "\(song.source.rawValue)|\(song.id)"
    }

    /// 后台救援串行链：连续失败按顺序搜/排队，
    /// 不乱序；同歌在途/已排队不重复。
    private func scheduleCrossPlatformRescue(for song: Song) {
        let key = Self.rescueKey(song)
        guard !rescueInFlight.contains(key),
              !rescueQueuedKeys.contains(key),
              !rescueCandidateKeys.contains(key)
        else { return }
        rescueInFlight.insert(key)
        let previous = rescueChain
        rescueChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.performRescue(for: song, key: key)
        }
    }

    private func performRescue(for song: Song, key: String) async {
        defer { rescueInFlight.remove(key) }
        let candidate = await findStrictPlayableCandidate(
            for: song)
        guard let candidate else {
            AppNotice.shared.show(
                "「\(KugouLiteClient.strippedAudioExtension(song.title))」其他平台无严格匹配可播版本")
            return
        }
        let candidateKey = Self.rescueKey(candidate)
        rescueCandidateKeys.insert(candidateKey)
        rescueQueuedKeys.insert(key)
        // 插到当前歌之后、已有救援之后，保失败顺序。
        if queue.isEmpty {
            queue = [candidate]
            currentIndex = 0
            currentSong = candidate
            AppNotice.shared.show(
                "已切到\(candidate.source.displayName)版本播放")
            await play(song: candidate)
            return
        }
        var insertAt = min(currentIndex + 1, queue.count)
        while insertAt < queue.count,
              rescueCandidateKeys.contains(
                Self.rescueKey(queue[insertAt])) {
            insertAt += 1
        }
        // 当前正停在失败歌且无下一首可跳（单曲队列/
        // 整圈停调）：直接播救援版不干等。
        let stuckOnFailed = currentSong.map {
            Self.rescueKey($0) == key
        } ?? false
        if stuckOnFailed, !isPlaying,
           queue.count <= 1 || autoSkipStreak >= queue.count {
            queue.insert(candidate, at: insertAt)
            currentIndex = insertAt
            currentSong = candidate
            AppNotice.shared.show(
                "已切到\(candidate.source.displayName)版本播放")
            await play(song: candidate)
            return
        }
        queue.insert(candidate, at: insertAt)
        persistProgress(force: true)
        AppNotice.shared.show(
            "已找到\(candidate.source.displayName)可播版本，"
            + "当前歌播完接着播")
    }

    /// 六平台互兜底：其他五平台并行搜，严格匹配
    /// （歌名+歌手+版本标识全等、时长差≤5 秒）
    /// 且取址验证可播才算数；平台序概念版/咪咕
    /// 免费优先。
    private func findStrictPlayableCandidate(
        for song: Song
    ) async -> Song? {
        let order: [MusicSource] = [
            .kugouLite, .migu, .netease, .qq, .kugou, .qishui,
        ].filter { $0 != song.source }
        // v151：存量歌名带 .mp3 后缀时搜索词先清洗，
        // 否则各平台搜不到严格匹配（真机实证）。
        let keyword = KugouLiteClient
            .strippedAudioExtension(song.title)
            + " " + song.artist
        var bySource: [MusicSource: [Song]] = [:]
        await withTaskGroup(
            of: (MusicSource, [Song]).self
        ) { group in
            for source in order {
                group.addTask { [api] in
                    let songs = (try? await api.search(
                        keyword: keyword, source: source)) ?? []
                    return (source, songs)
                }
            }
            for await (source, songs) in group {
                bySource[source] = songs
            }
        }
        for source in order {
            for candidate in bySource[source] ?? []
            where Self.isStrictMatch(song, candidate) {
                let session = sessionStore.session(for: source)
                if (try? await resolver.resolve(
                    song: candidate, quality: .auto,
                    session: session)) != nil {
                    return candidate
                }
            }
        }
        return nil
    }

    /// 严格匹配真值表：基础歌名等 ∧ 歌手集合等 ∧
    /// 版本标识集等 ∧ 时长差≤5s（双方已知时）。
    /// live/翻唱/伴奏/Remix 等任一不同即不匹配。
    static func isStrictMatch(_ a: Song, _ b: Song) -> Bool {
        let ta = titleParts(a.title)
        let tb = titleParts(b.title)
        guard !ta.base.isEmpty, ta.base == tb.base,
              ta.tags == tb.tags,
              artistSet(a.artist) == artistSet(b.artist),
              !artistSet(a.artist).isEmpty
        else { return false }
        if a.duration > 0, b.duration > 0,
           abs(a.duration - b.duration) > 5 {
            return false
        }
        return true
    }

    private static let versionTags: [String: String] = [
        "live": "live", "现场": "live", "演唱会": "live",
        "翻唱": "cover", "cover": "cover",
        "伴奏": "instrumental", "纯音乐": "instrumental",
        "instrumental": "instrumental",
        "remix": "remix", "混音": "remix", "dj": "dj",
        "加速": "speed", "慢速": "slow", "变速": "speed",
        "acoustic": "acoustic", "不插电": "acoustic",
        "unplugged": "acoustic", "钢琴": "piano",
        "吉他": "guitar", "demo": "demo",
        "片段": "preview", "试听": "preview",
    ]

    private static func titleParts(
        _ title: String
    ) -> (base: String, tags: Set<String>) {
        // v151：归一先剥音频后缀——「阿拉斯加海湾
        // .mp3」与「阿拉斯加海湾」须同 base（此前
        // 只去标点留 mp3 三字母，严格匹配必 miss）。
        // 真值表：「歌.mp3」→歌；「歌（Live）.flac」
        // → base 歌 + tags{live}；「Mr. Big」不变。
        let lower = KugouLiteClient
            .strippedAudioExtension(title).lowercased()
        var tags = Set<String>()
        for (word, tag) in versionTags where lower.contains(word) {
            tags.insert(tag)
        }
        var base = lower
        // 去括号段（版本/feat 标注都在括号里，标签
        // 已单独抽取比对，基础名只比括号外）。
        while let open = base.firstIndex(where: {
            $0 == "(" || $0 == "（" || $0 == "[" || $0 == "【"
        }), let close = base[open...].firstIndex(where: {
            $0 == ")" || $0 == "）" || $0 == "]" || $0 == "】"
        }) {
            base.removeSubrange(open...close)
        }
        // 尾缀版本词剥离（无括号形，如「歌名 Live」）。
        for word in versionTags.keys {
            if base.hasSuffix(word) {
                base = String(base.dropLast(word.count))
            }
        }
        let cleaned = base.filter {
            !$0.isWhitespace && !$0.isPunctuation
        }
        return (cleaned, tags)
    }

    private static func artistSet(_ artist: String) -> Set<String> {
        let separators = CharacterSet(
            charactersIn: "/、,&+·")
        return Set(
            artist.lowercased()
                .components(separatedBy: separators)
                .map {
                    $0.filter {
                        !$0.isWhitespace && !$0.isPunctuation
                    }
                }
                .filter { !$0.isEmpty })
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
            // v114（紧急修复）：推进前先摘除本任务句柄。
            // 本任务正是经 next() → play() 推进的那一发，
            // play() 入口要作废「待发跳歌」——句柄不先摘，
            // 被作废的就是正在执行的自己（自取消毒化，
            // 见 play() 入口注释与 V114-NOTES 根因）。摘
            // 柄与推进之间无挂起点（MainActor 串行），
            // 顺序确定；摘后 play() 的 cancel 落空，自动
            // 推进与手动播放走完全等价的重置。
            self.autoSkipTask = nil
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

            guard player.currentItem != nil, playbackError == nil else { return }
            player.play()
            isPlaying = true
            updateNowPlaying()
        }
    }

    /// v114/v139：切换播放模式（顺序 → 随机 → 单曲
    /// 循环 → 顺序三态轮转）——两处按钮（播放卡片、
    /// 播放页）共用。落盘持久化（rawValue，冷启动
    /// loadPlayMode 恢复，含单曲循环）+ AppNotice
    /// 轻提示当前模式。
    func togglePlayMode() {
        switch playMode {
        case .sequential: playMode = .shuffle
        case .shuffle: playMode = .repeatOne
        case .repeatOne: playMode = .sequential
        }
        UserDefaults.standard.set(
            playMode.rawValue, forKey: Self.playModeDefaultsKey)
        AppNotice.shared.show(playMode.displayName)
    }

    private static func loadPlayMode() -> PlayMode {
        guard let raw = UserDefaults.standard.string(
                forKey: playModeDefaultsKey),
              let mode = PlayMode(rawValue: raw) else {
            return .sequential
        }
        return mode
    }

    /// v139：自然播完的推进（真值表见 PlayMode 注释）。
    /// 单曲循环在此分流：重播当前歌、不跳下一首——走
    /// play() 重新取址（旧地址可能已过期）+ 歌词重载，
    /// currentIndex/currentSong 不动；其余模式走 next()
    /// 与手动下一曲同选法。手动/锁屏下一曲与失败自动
    /// 跳歌不经本函数、直走 next()，单曲循环下照常
    /// 切到队列下一首（播不了也不困在本首无限重播）。
    private func handleTrackEnded() async {
        // v149：下一位是救援版时优先播救援（随机/
        // 单曲循环不吞），播完回正常队列序位推进。
        if queue.indices.contains(currentIndex + 1),
           rescueCandidateKeys.contains(
            Self.rescueKey(queue[currentIndex + 1])) {
            currentIndex += 1
            currentSong = queue[currentIndex]
            AppNotice.shared.show(
                "切到\(queue[currentIndex].source.displayName)"
                + "可播版本")
            persistProgress(force: true)
            await play(song: queue[currentIndex])
            return
        }
        if playMode == .repeatOne, let song = currentSong {
            persistProgress(force: true)
            await play(song: song)
            return
        }
        await next()
    }

    func next() async {
        guard !queue.isEmpty else { return }
        // v114/v139：选「下一首」按当前模式——顺序 =
        // 队列序位下一首；随机 = 全队列随机抽一首且
        // 避开当前这首（队列只剩一首时只能是它自己）；
        // 单曲循环 = 队列序位下一首（本函数只承接手动/
        // 锁屏下一曲与失败自动跳歌，自然播完的重播在
        // handleTrackEnded 分流，不进这里）。真值表见
        // PlayMode 注释。
        let nextIndex: Int
        switch playMode {
        case .sequential, .repeatOne:
            nextIndex = (currentIndex + 1) % queue.count
        case .shuffle:
            if queue.count > 1 {
                var candidate = currentIndex
                while candidate == currentIndex {
                    candidate = Int.random(in: 0..<queue.count)
                }
                nextIndex = candidate
            } else {
                nextIndex = currentIndex
            }
        }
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

    /// v151 播放器层真值表（概念版，v150 取址全绿
    /// 播不出后补）：
    /// | item 状态 | 候选 | 动作 |
    /// | failed | stash 有下一候选且本代次重试<3 |
    ///   探针记 playerfail 后同代次换候选重试，
    ///   不弹浮窗、不触发救援、不记失败计数 |
    /// | failed | 候选尽/重试满/非概念版 | 原失败
    ///   汇合（浮窗+救援+2 秒跳歌） |
    /// | readyToPlay | — | 清失败计数与候选重试计数 |
    /// 概念版 asset 带与预检同款 UA/Referer 头
    /// （裸 AVPlayerItem 无头，CDN 防盗链时必挂；
    /// 其余平台不动，避免回归）。
    private func startItem(
        url: URL, song: Song, startAt: TimeInterval,
        generation: Int
    ) {
        let item: AVPlayerItem
        if song.source == .kugouLite, url.isFileURL == false {
            let asset = AVURLAsset(
                url: url,
                options: [
                    // Xcode 26 SDK 已无此常量符号，用其
                    // 原始键名字符串（值即键名本身）。
                    "AVURLAssetHTTPHeaderFieldsKey":
                        KugouLiteClient.playbackHeaders,
                ])
            item = AVPlayerItem(asset: asset)
        } else {
            item = AVPlayerItem(url: url)
        }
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
                    // v114：现任校验——失败的 item 必须仍是
                    // 当前 item 才处理；被换掉的旧 item 迟到
                    // 失败直接丢弃，不给用户的新歌记跳。
                    guard self.player.currentItem === observed
                    else { return }
                    // v151：探针记 player error
                    // domain/code + scheme/host/ext
                    // （不记完整 URL/凭证），概念版
                    // 落 kgl-auth 探针与其余取址程同链。
                    let nsError = observed.error as NSError?
                    let probeLine =
                        "play playerfail domain="
                        + "\(nsError?.domain ?? "-")"
                        + " code=\(nsError?.code ?? 0)"
                        + " scheme=\(url.scheme ?? "-")"
                        + " host=\(String((url.host ?? "-").prefix(40)))"
                        + " ext=\(url.pathExtension.lowercased())"
                    if song.source == .kugouLite {
                        KugouLiteClient.shared
                            .noteAuthProbe(probeLine)
                        if self.candidateRetryGeneration
                            != generation {
                            self.candidateRetryGeneration =
                                generation
                            self.candidateRetryCount = 0
                        }
                        if generation == self.playGeneration,
                           self.candidateRetryCount < 3,
                           let next = KugouLiteClient.shared
                            .nextPlayCandidate(
                                songID: song.id, after: url) {
                            self.candidateRetryCount += 1
                            KugouLiteClient.shared
                                .noteAuthProbe(
                                    "play retry n="
                                    + "\(self.candidateRetryCount)"
                                    + " host="
                                    + String(
                                        (next.url.host ?? "-")
                                            .prefix(40)))
                            self.startItem(
                                url: next.url, song: song,
                                startAt: startAt,
                                generation: generation)
                            return
                        }
                    }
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
                    // v114：走统一汇合点（同代次去重，见
                    // noteFailureAndScheduleSkip）。
                    if let notice = self.playbackError {
                        self.noteFailureAndScheduleSkip(
                            message: notice)
                    }
                }
                return
            }
            guard observed.status == .readyToPlay else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // v113：真播起来了——连续失败计数清零，
                // 自动跳歌的整圈停调重新计。
                // v114：失败记账全清零——计数、汇合去重
                // 标记一并归零，待发跳歌已在 play() 入口
                // 摘除；下一首（无论手动还是自动推进到
                // 的）都从干净态起步，不继承上一首失败。
                self.autoSkipStreak = 0
                self.failureNotedGeneration = 0
                self.candidateRetryCount = 0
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
        ) { [weak self] notification in
            guard let self else { return }
            // v139：自然播完走 handleTrackEnded（单曲
            // 循环重播当前歌，其余模式 next() 推进）；
            // 现任校验与中途失败路同口径——通知 item
            // 必须是当前 item，旧 item 迟到的播完事件
            // 不许把用户的新歌推进/重播掉。
            let endedItem = notification.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self,
                      endedItem === self.player.currentItem
                else { return }
                await self.handleTrackEnded()
            }
        }
        // v114：播放中途失败——item 已开播后地址过期/断流
        // 失败（AVPlayerItemFailedToPlayToEndTime）。此前
        // 无人观察：播放静默僵住、isPlaying 假活、无浮窗
        // 不跳歌。现与取址失败同一收敛：通知 item 必须是
        // 当前 item 才处理，先写诊断行（enterFailedState
        // 的文案优先取诊断行），再走 enterFailedState →
        // 统一汇合点浮窗 + 2 秒跳歌（同代次去重防与
        // status .failed 对同一 item 双记）。
        endFailureObservation = NotificationCenter.default
            .addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: nil, queue: .main
            ) { [weak self] notification in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          let item = notification.object
                            as? AVPlayerItem,
                          item === self.player.currentItem,
                          let song = self.currentSong else { return }
                    let error = notification.userInfo?[
                        AVPlayerItemFailedToPlayToEndTimeErrorKey
                    ] as? Error
                    let message = error?.localizedDescription
                        ?? "未知播放错误"
                    // v151：中途失败同记 domain/code
                    // + host/ext（概念版落 kgl 探针）。
                    if song.source == .kugouLite {
                        let nsError = error as NSError?
                        let itemURL = (item.asset
                            as? AVURLAsset)?.url
                        KugouLiteClient.shared
                            .noteAuthProbe(
                                "play midfail domain="
                                + "\(nsError?.domain ?? "-")"
                                + " code=\(nsError?.code ?? 0)"
                                + " host="
                                + String(
                                    (itemURL?.host ?? "-")
                                        .prefix(40))
                                + " ext="
                                + (itemURL?.pathExtension
                                    .lowercased() ?? "-"))
                    }
                    PlaybackDiagnosticCenter.shared.record(
                        "播放器错误（\(song.source.displayName)）：\(message)"
                    )
                    self.enterFailedState(
                        song: song,
                        error: error ?? SourceError.noURLReturned)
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
        if let coverURL = song.resolvedCoverURL {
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
