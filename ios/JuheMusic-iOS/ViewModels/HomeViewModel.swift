import Combine
import Foundation

/// v31：搜索分组状态（逐源一份）——三源并发同搜、按平台分组同屏，
/// 单源失败只落在自己组里，不拖垮整页。
struct SearchGroupState {
    var songs: [Song] = []
    var isLoading = false
    var errorText: String?
    /// v113（V99-SPEC 1）：展开态——展开显示全部已拉结果
    /// （收起只显示前 20 首）；loadedAll = 已拉全量；
    /// isLoadingAll = 全量拉取在途；expandErrorText =
    /// 全量拉取失败小字（保留已加载部分、不整组报错）。
    var expanded = false
    var isLoadingAll = false
    var loadedAll = false
    var expandErrorText: String?
}

/// 首页 ViewModel：搜索（400ms 防抖、三源并发分组）+ 推荐加载。
@MainActor
final class HomeViewModel: ObservableObject {
    /// v31：搜索分组与展示顺序恒定（网易云 → QQ音乐 → 汽水，对安卓截图）。
    /// v83：酷狗加入搜索，排汽水后（四源并发分组）。
    static let searchSourceOrder: [MusicSource] = [.netease, .qq, .qishui, .kugou]

    @Published var keyword = ""
    @Published var searchGroups: [MusicSource: SearchGroupState] = [:]
    @Published var isSearching = false
    @Published var errorMessage: String?
    /// v24：点开推荐歌单拉空时的可见提示。v23 是拉空就静默返回（审计
    /// C.1），用户点了完全没反应；现在拉空把原因写到这里，首页显示。
    @Published var playlistNotice: String?

    let recommendationsService = RecommendationsService()

    private let api: MusicSourceAPI
    /// v21：推荐加载要带当前音源的会话（QQ 每日推荐/我喜欢是登录用户数据）。
    private let sessionStore: SessionStore
    private var searchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(api: MusicSourceAPI = DefaultMusicSourceAPI(), sessionStore: SessionStore = .shared) {
        self.api = api
        self.sessionStore = sessionStore
        // v26（审计 §2/L）：转发 RecommendationsService 的变更通知。
        // 此前它只是被 HomeViewModel 以普通 let 持有，不是 @Published、
        // 视图也不直接观察它——它自己 @Published（sections/isLoading）
        // 变化发出的 objectWillChange 没人订阅，load 完成后首页不重绘，
        // 推荐/歌单区冻在首帧的加载态，非得点一下搜索（改了 keyword
        // 等本 ViewModel 的 @Published）才连带刷新出来。转发后数据
        // 一落地视图就重绘，不再需要点搜索解冻。
        recommendationsService.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// v32（BUG 1 附带）：同组结果按 音源+id 去重（保留先出现者）。
    /// 上游搜索会返回同 id 重复条目，而搜索列表 ForEach 以 Song.id 为
    /// 行身份 — 重复 id 让 SwiftUI 行复用错乱（录像里来源标签与波形
    /// 标记双份重叠），且两行会同时满足 currentSong == song 一起亮起
    /// 正在播标记。落地先去重，行身份在组内唯一。
    private static func deduplicated(_ songs: [Song]) -> [Song] {
        var seen = Set<String>()
        return songs.filter {
            seen.insert("\($0.source.rawValue):\($0.id)").inserted
        }
    }

    /// 已加载总数（顶部「已加载 N 首」）。
    var totalSearchCount: Int {
        Self.searchSourceOrder.reduce(0) { $0 + (searchGroups[$1]?.songs.count ?? 0) }
    }

    /// 任一组带失败小字（整页空提示与逐组小字二选一用）。
    var hasSearchError: Bool {
        searchGroups.values.contains { $0.errorText != nil }
    }

    func searchGroupSongs(_ source: MusicSource) -> [Song] {
        searchGroups[source]?.songs ?? []
    }

    /// 按展示顺序合并的全部搜索结果（「播放搜索结果」与合并队列用）。
    func mergedSearchResults() -> [Song] {
        Self.searchSourceOrder.flatMap { searchGroupSongs($0) }
    }

    /// v36（ITEM P3）：搜索代次与逐源任务/看门狗。每次关键词变化
    /// 代次 +1 并掐掉上一代的取数与看门狗；旧代次的结果一律作废。
    private var searchGeneration = 0
    private var searchFetchTasks: [MusicSource: Task<Void, Never>] = [:]
    private var searchWatchdogs: [MusicSource: Task<Void, Never>] = [:]
    /// v113：展开拉全量的逐源任务（新搜索一代全部作废）。
    private var searchExpandTasks: [MusicSource: Task<Void, Never>] = [:]

    /// 关键词变化时调用：400ms 防抖后三源并发搜索（v31 安卓同款分组）。
    /// 每源独立落地：先回来的先显示，失败只写进自己组的小字。
    /// v36（ITEM P3）：落地保证改由「逐源任务 + 看门狗」承担——
    /// v34 的 withThrowingTaskGroup 赛跑有个结构性漏洞：group 作用
    /// 域退出前必须等**全部**子任务结束，cancelAll 只是协作式取消，
    /// 真实搜索那发若悬在不响应取消的等待里（汽水多页串行 + 换证
    /// + 整段重试、或连接半开），定时器赢了也落不了地，列永远停
    /// 在「搜索中…」（v35 真机实证网易/汽水两列转圈远超 20 秒）。
    /// 现在取数任务只负责「回来且该列还在等、代次没变」时落地；
    /// 看门狗到 20 秒直接把该列判超时落地并掐掉取数任务——UI
    /// 状态与底层调用是否配合取消彻底解耦，每列必在 20 秒内落到
    /// 结果/空/失败原因三态之一。
    func searchKeywordChanged() {
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        for task in searchFetchTasks.values { task.cancel() }
        searchFetchTasks = [:]
        for task in searchWatchdogs.values { task.cancel() }
        searchWatchdogs = [:]
        for task in searchExpandTasks.values { task.cancel() }
        searchExpandTasks = [:]
        let keyword = keyword.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else {
            searchGroups = [:]
            isSearching = false
            errorMessage = nil
            return
        }
        isSearching = true
        errorMessage = nil
        let api = api
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, generation == self.searchGeneration
            else { return }
            for source in Self.searchSourceOrder {
                searchGroups[source] = SearchGroupState(isLoading: true)
            }
            isSearching = true
            for source in Self.searchSourceOrder {
                startSearchFetch(
                    source: source, keyword: keyword,
                    generation: generation, api: api
                )
            }
        }
    }

    /// v36（ITEM P3）：单源取数 + 20 秒看门狗（见 searchKeywordChanged
    /// 的定因注释）。取数结果落地条件：代次未变且该列仍在加载——
    /// 被新搜索取代、或已被看门狗判超时的列，迟到结果一律丢弃。
    private func startSearchFetch(
        source: MusicSource, keyword: String,
        generation: Int, api: MusicSourceAPI
    ) {
        searchFetchTasks[source] = Task {
            let result: Result<[Song], Error>
            do {
                result = .success(
                    try await api.search(keyword: keyword, source: source)
                )
            } catch {
                result = .failure(error)
            }
            guard generation == self.searchGeneration,
                  self.searchGroups[source]?.isLoading == true else { return }
            self.searchWatchdogs[source]?.cancel()
            switch result {
            case .success(let songs):
                searchGroups[source] = SearchGroupState(
                    songs: Self.deduplicated(songs)
                )
            case .failure(let error):
                searchGroups[source] = SearchGroupState(
                    errorText: Self.searchErrorText(error, source: source)
                )
            }
            refreshSearchingFlag()
        }
        searchWatchdogs[source] = Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled,
                  generation == self.searchGeneration,
                  self.searchGroups[source]?.isLoading == true else { return }
            self.searchFetchTasks[source]?.cancel()
            self.searchGroups[source] = SearchGroupState(
                errorText: "搜索超时（20 秒未返回），请稍后重试"
            )
            self.refreshSearchingFlag()
        }
    }

    private func refreshSearchingFlag() {
        isSearching = Self.searchSourceOrder.contains {
            searchGroups[$0]?.isLoading == true
        }
    }

    /// v113（V99-SPEC 1）：展开 / 收起一格。收起只翻标记
    /// （已拉全量保留，再展开不重拉）；展开且未拉全时走
    /// api.searchAll 按平台翻页拉到尽头，落地条件与首面
    /// 同口径（代次未变）；失败只写 expandErrorText、
    /// 保留已加载的前 20 首，不整组报错。
    func toggleSearchExpand(_ source: MusicSource) {
        guard var state = searchGroups[source] else { return }
        if state.expanded {
            state.expanded = false
            searchGroups[source] = state
            return
        }
        state.expanded = true
        searchGroups[source] = state
        guard !state.loadedAll, !state.isLoadingAll,
              state.errorText == nil else { return }
        let keyword = keyword.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return }
        let generation = searchGeneration
        searchGroups[source]?.isLoadingAll = true
        searchGroups[source]?.expandErrorText = nil
        searchExpandTasks[source]?.cancel()
        let api = api
        searchExpandTasks[source] = Task {
            let result: Result<[Song], Error>
            do {
                result = .success(try await api.searchAll(
                    keyword: keyword, source: source))
            } catch {
                result = .failure(error)
            }
            guard generation == self.searchGeneration,
                  var current = self.searchGroups[source]
            else { return }
            current.isLoadingAll = false
            switch result {
            case .success(let songs):
                current.songs = Self.deduplicated(songs)
                current.loadedAll = true
            case .failure(let error):
                current.expandErrorText = Self.searchErrorText(
                    error, source: source)
            }
            self.searchGroups[source] = current
        }
    }

    /// v36（ITEM P3）：失败文案带具体信息（SourceError 的
    /// displayMessage 含 HTTP 状态/服务端 code/原文摘要；其余走
    /// localizedDescription），下一张截图即可定因，不再只有泛化
    /// 一句。汽水票据真死仍明示重扫（v35 口径保留）：搜索已走与
    /// 播放同一套 ensure-token + 28001003 重试，走到这里的
    /// loginExpired / tokenExchangeFailed 就是票据被服务端作废。
    private static func searchErrorText(
        _ error: Error, source: MusicSource
    ) -> String {
        if source == .qishui, let qishuiError = error as? QishuiError {
            switch qishuiError {
            case .loginExpired(_), .tokenExchangeFailed(_):
                return "登录已过期，请重新扫码"
            default:
                break
            }
        }
        if let sourceError = error as? SourceError {
            return sourceError.displayMessage
        }
        return error.localizedDescription
    }

    /// v23（工作流 D）：首页是双平台聚合，与搜索的分组状态无关，
    /// 两边会话都传给推荐服务合并加载。v28：三边会话（含汽水）。
    /// v28：缓存先行在 RecommendationsService.load 内（先渲染落盘
    /// 缓存、未过期不重拉）；force=true 供下拉刷新绕过 TTL。
    /// v58：force=true（唯一调用点 = 首页下拉刷新）改走服务层
    /// forceManualRefresh——手动 = 强制刷新：非托管任务承载、
    /// 抢占自动路、必达发布，不再被 .refreshable 的托管取消
    /// 顶成「手动未达 任务取消」；诊断戳仍记「手动」（v44）。
    func loadRecommendations(force: Bool = false) async {
        if force {
            await recommendationsService.forceManualRefresh(
                api: api,
                qqSession: sessionStore.session(for: .qq),
                neteaseSession: sessionStore.session(for: .netease),
                qishuiSession: sessionStore.session(for: .qishui),
                kugouSession: sessionStore.session(for: .kugou)
            )
            return
        }
        await recommendationsService.load(
            api: api,
            qqSession: sessionStore.session(for: .qq),
            neteaseSession: sessionStore.session(for: .netease),
            qishuiSession: sessionStore.session(for: .qishui),
            kugouSession: sessionStore.session(for: .kugou),
            force: false,
            syncSource: "自动"
        )
    }

    /// v43（ITEM W2）立、v44 订正、v45 缩窗：前台重验转发——回
    /// 前台 / 切回首页标签时每次都调，是否合并由服务层的 1 秒
    /// 合并窗决定；全量 load 在途时服务层直接让路（v45）。
    func revalidateFavorites() async {
        await recommendationsService.revalidateFavoritesIfStale(
            api: api,
            qqSession: sessionStore.session(for: .qq),
            neteaseSession: sessionStore.session(for: .netease),
            qishuiSession: sessionStore.session(for: .qishui),
            kugouSession: sessionStore.session(for: .kugou)
        )
    }

    /// v56：退后台停指纹快轮询转发——HomeView 的 scenePhase
    /// 离开 .active 时调（iOS 不允许后台轮询）；回前台的重验
    /// 收尾会重新启轮询，不经本方法。
    func stopFavoritesFastPoll() async {
        await recommendationsService.stopFastPolling()
    }

    /// v23（工作流 D）：点开一个推荐歌单时拉它的全部歌曲（打开歌单页用）。
    /// v24：拉空不再静默——原因写进 playlistNotice 在首页可见处显示。
    func fetchPlaylistSongs(_ ref: PlaylistRef) async -> [Song] {
        let songs = await api.playlistSongs(
            ref: ref,
            qqSession: sessionStore.session(for: .qq),
            neteaseSession: sessionStore.session(for: .netease),
            qishuiSession: sessionStore.session(for: .qishui)
        )
        if songs.isEmpty {
            // v30（B 审计④）：汽水拉空时把客户端记下的失败原文
            // （HTTP 状态 + 服务端 message 摘要）拼进提示，不再
            // 只剩一句泛化的「拉不到」。
            if ref.source == .qishui,
               let detail = QishuiClient.shared.lastPlaylistError,
               !detail.isEmpty {
                playlistNotice = "汽水歌单「\(ref.title)」拉取失败：\(detail)"
            } else {
                playlistNotice = "歌单「\(ref.title)」暂时拉不到歌曲（网络异常，或该歌单需要登录后才能打开），请稍后重试"
            }
        } else {
            playlistNotice = nil
        }
        return songs
    }

    /// v31：点搜索结果中的一首——以它所在平台组为队列、从该首开始播
    /// （与该组「播放本列」同一队列语义）。
    func playSearchResult(
        _ song: Song, in groupSongs: [Song], playback: PlaybackService
    ) async {
        guard let index = groupSongs.firstIndex(of: song) else { return }
        await playback.playQueue(groupSongs, startingAt: index)
    }

    /// v31：顶部「播放搜索结果」——按展示顺序合并三组为队列、从头播。
    func playAllSearchResults(playback: PlaybackService) async {
        let merged = mergedSearchResults()
        guard !merged.isEmpty else { return }
        await playback.playQueue(merged, startingAt: 0)
    }

    /// v31：每组「播放本列」——只以该组为队列、从头播。
    func playSearchGroup(_ source: MusicSource, playback: PlaybackService) async {
        let songs = searchGroupSongs(source)
        guard !songs.isEmpty else { return }
        await playback.playQueue(songs, startingAt: 0)
    }
}
