import Combine
import Foundation

/// 首页 ViewModel：搜索（400ms 防抖）+ 推荐加载 + 音源切换。
@MainActor
final class HomeViewModel: ObservableObject {
    @Published var keyword = ""
    @Published var searchResults: [Song] = []
    @Published var isSearching = false
    @Published var selectedSource: MusicSource = .netease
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

    /// 关键词变化时调用：400ms 防抖后搜索。
    func searchKeywordChanged() {
        searchTask?.cancel()
        let keyword = keyword.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            do {
                let results = try await api.search(keyword: keyword, source: selectedSource)
                guard !Task.isCancelled else { return }
                searchResults = results
                errorMessage = results.isEmpty ? "没有找到相关歌曲" : nil
                isSearching = false
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = (error as? SourceError)?.displayMessage
                    ?? error.localizedDescription
                isSearching = false
            }
        }
    }

    /// 音源切换：清空搜索结果并重载推荐。
    func sourceChanged() {
        searchResults = []
        keyword = ""
        errorMessage = nil
        Task { await loadRecommendations() }
    }

    /// v23（工作流 D）：首页是双平台聚合，与搜索用的 selectedSource 无关，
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

    /// 播搜索结果中的一首（整组结果进队列，从该下标开始）。
    func playResult(_ song: Song, playback: PlaybackService) async {
        guard let index = searchResults.firstIndex(of: song) else { return }
        await playback.playQueue(searchResults, startingAt: index)
    }
}
