import Foundation

/// 首页 ViewModel：搜索（400ms 防抖）+ 推荐加载 + 音源切换。
@MainActor
final class HomeViewModel: ObservableObject {
    @Published var keyword = ""
    @Published var searchResults: [Song] = []
    @Published var isSearching = false
    @Published var selectedSource: MusicSource = .netease
    @Published var errorMessage: String?

    let recommendationsService = RecommendationsService()

    private let api: MusicSourceAPI
    /// v21：推荐加载要带当前音源的会话（QQ 每日推荐/我喜欢是登录用户数据）。
    private let sessionStore: SessionStore
    private var searchTask: Task<Void, Never>?

    init(api: MusicSourceAPI = DefaultMusicSourceAPI(), sessionStore: SessionStore = .shared) {
        self.api = api
        self.sessionStore = sessionStore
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

    func loadRecommendations() async {
        await recommendationsService.load(
            source: selectedSource,
            session: sessionStore.session(for: selectedSource),
            api: api
        )
    }

    /// 播搜索结果中的一首（整组结果进队列，从该下标开始）。
    func playResult(_ song: Song, playback: PlaybackService) async {
        guard let index = searchResults.firstIndex(of: song) else { return }
        await playback.playQueue(searchResults, startingAt: index)
    }
}
