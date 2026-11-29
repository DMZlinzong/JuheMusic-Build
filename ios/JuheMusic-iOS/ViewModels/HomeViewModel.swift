import Combine
import Foundation

/// v31：搜索分组状态（逐源一份）——三源并发同搜、按平台分组同屏，
/// 单源失败只落在自己组里，不拖垮整页。
struct SearchGroupState {
    var songs: [Song] = []
    var isLoading = false
    var errorText: String?
}

/// 首页 ViewModel：搜索（400ms 防抖、三源并发分组）+ 推荐加载。
@MainActor
final class HomeViewModel: ObservableObject {
    /// v31：搜索分组与展示顺序恒定（网易云 → QQ音乐 → 汽水，对安卓截图）。
    static let searchSourceOrder: [MusicSource] = [.netease, .qq, .qishui]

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

    /// 关键词变化时调用：400ms 防抖后三源并发搜索（v31 安卓同款分组）。
    /// 每源独立落地：先回来的先显示，失败只写进自己组的小字。
    func searchKeywordChanged() {
        searchTask?.cancel()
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
            guard !Task.isCancelled else { return }
            for source in Self.searchSourceOrder {
                searchGroups[source] = SearchGroupState(isLoading: true)
            }
            await withTaskGroup(
                of: (MusicSource, Result<[Song], Error>).self
            ) { group in
                for source in Self.searchSourceOrder {
                    group.addTask {
                        do {
                            return (source, .success(
                                try await Self.searchWithTimeout(
                                    api: api, keyword: keyword, source: source
                                )
                            ))
                        } catch {
                            return (source, .failure(error))
                        }
                    }
                }
                for await (source, result) in group {
                    // 关键词已被新输入取代时，旧结果不许落地。
                    guard !Task.isCancelled,
                          keyword == self.keyword.trimmingCharacters(in: .whitespaces)
                    else { return }
                    switch result {
                    case .success(let songs):
                        searchGroups[source] = SearchGroupState(
                            songs: Self.deduplicated(songs)
                        )
                    case .failure(let error):
                        var message = (error as? SourceError)?.displayMessage
                            ?? error.localizedDescription
                        // v35（ITEM D）：汽水票据真死时该列明示
                        // 「登录已过期，请重新扫码」，不给泛化失败
                        // 文案（搜索已走与播放同一套 ensure-token +
                        // 28001003 重试，走到这里的 loginExpired /
                        // tokenExchangeFailed 就是票据被服务端作废）。
                        if source == .qishui, let qishuiError = error as? QishuiError {
                            switch qishuiError {
                            case .loginExpired, .tokenExchangeFailed(_):
                                message = "登录已过期，请重新扫码"
                            default:
                                break
                            }
                        }
                        searchGroups[source] = SearchGroupState(errorText: message)
                    }
                    isSearching = Self.searchSourceOrder.contains {
                        searchGroups[$0]?.isLoading == true
                    }
                }
            }
        }
    }

    /// v34（ITEM 3）：单源搜索硬超时 20 秒——真实搜索与定时器赛跑，
    /// 先到者赢；超时以「搜索超时」错误落地该组。网易组真机实证过
    /// 永远停在「搜索中…」（请求无超时被挂住），自此任何一源都
    /// 不许无限转圈：要么出结果，要么在组内显示原因小字。
    private static func searchWithTimeout(
        api: MusicSourceAPI, keyword: String, source: MusicSource
    ) async throws -> [Song] {
        try await withThrowingTaskGroup(of: [Song].self) { group in
            group.addTask {
                try await api.search(keyword: keyword, source: source)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw SourceError.network(NSError(
                    domain: "JuheMusic.searchTimeout", code: -1001,
                    userInfo: [NSLocalizedDescriptionKey: "搜索超时，请稍后重试"]
                ))
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// v23（工作流 D）：首页是双平台聚合，与搜索的分组状态无关，
    /// 两边会话都传给推荐服务合并加载。v28：三边会话（含汽水）。
    /// v28：缓存先行在 RecommendationsService.load 内（先渲染落盘
    /// 缓存、未过期不重拉）；force=true 供下拉刷新绕过 TTL。
    func loadRecommendations(force: Bool = false) async {
        await recommendationsService.load(
            api: api,
            qqSession: sessionStore.session(for: .qq),
            neteaseSession: sessionStore.session(for: .netease),
            qishuiSession: sessionStore.session(for: .qishui),
            force: force
        )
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
