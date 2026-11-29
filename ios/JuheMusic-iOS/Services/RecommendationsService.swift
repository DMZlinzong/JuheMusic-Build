import Foundation

/// 歌单引用（v23 工作流 D）：推荐歌单区的项指向一个平台歌单，
/// 点开时再拉歌单内歌曲打开歌单页。
struct PlaylistRef: Equatable {
    var source: MusicSource
    var id: String
    var title: String
}

/// 推荐内容：一组 + 若干项。项要么是一首歌（可直接播），要么是一个关键词
///（点按后按关键词搜索——用于本地兜底内容，保证推荐区在任何情况下都有可点的东西），
/// 要么是一个歌单引用（v23：推荐歌单区），要么是占位行（v23：某平台该区
/// 内容需登录而用户未登录时明示「登录后可见」，不造假内容）。
struct RecommendationItem: Identifiable {
    let id = UUID()
    var title: String
    var subtitle: String?
    var song: Song?
    var keyword: String?
    var playlist: PlaylistRef?
    /// 占位行：点按无动作，文案明示原因（如「登录网易云后可见」）。
    var isPlaceholder: Bool = false
    /// 来源标签兜底（歌曲/歌单项可由 song/playlist 的 source 推出，
    /// 占位行用这个字段标明是哪个平台）。
    var sourceTag: String?

    /// 显示用来源标签：QQ音乐 / 网易云音乐。
    var displaySourceTag: String? {
        song?.source.displayName ?? playlist?.source.displayName ?? sourceTag
    }
}

struct RecommendationSection: Identifiable {
    let id = UUID()
    var title: String
    var items: [RecommendationItem]
    /// v23：本区完整歌曲列表（收藏歌曲区显示有上限，「全部 >」与点开
    /// 歌单页时用完整列表）；nil 时用 items 里的歌曲。
    var allSongs: [Song]? = nil
}

/// 首页推荐服务。
/// 先调音源的推荐接口；接口不可用或返回空时，用本地快捷搜索兜底
///（明确标注为本地内容，不是服务器推荐）。
final class RecommendationsService: ObservableObject {
    @Published private(set) var sections: [RecommendationSection] = []
    @Published private(set) var isLoading = false
    /// v21：最近一次加载的诊断（QQ 用户数据的逐项成败与服务端 code）。
    /// 首页推荐区底部小字显示——失败时不再像 v20 之前那样静默换成本地兜底、
    /// 用户和开发都看不到原因。
    @Published private(set) var lastDiagnostic: String?

    /// v23（工作流 D）：首页改双平台聚合——每日推荐 + 推荐歌单（上部）与
    /// 收藏歌曲（下部）都把 QQ 与网易的真实内容合并展示、逐项标来源；
    /// 某平台的内容需登录而未登录时给占位行，不造假。两平台都拿不到
    /// 任何真实内容时才退本地快捷搜索兜底（并在诊断里写明）。
    func load(api: MusicSourceAPI, qqSession: MusicSession?, neteaseSession: MusicSession?) async {
        await MainActor.run { isLoading = true }
        let result = await api.homeFeed(qqSession: qqSession, neteaseSession: neteaseSession)
        let hasRealContent = result.sections.contains { section in
            section.items.contains { $0.song != nil || $0.playlist != nil }
        }
        await MainActor.run {
            if hasRealContent {
                self.sections = result.sections
                self.lastDiagnostic = result.diagnostic
            } else {
                self.sections = Self.localFallback(source: .qq)
                self.lastDiagnostic = result.diagnostic
                    + "；两平台暂无可展示内容，已显示本地快捷搜索"
            }
            // v26（审计 §2.1 次要瑕疵）：关灯与 sections 赋值收回同一
            // MainActor 块。此前 defer 把 isLoading=false 扔进游离
            // Task，与 sections 赋值无顺序保证。
            self.isLoading = false
        }
    }

    /// 本地兜底：快捷搜索入口。不是服务器推荐数据，不要冒充。
    static func localFallback(source: MusicSource) -> [RecommendationSection] {
        let keywords = ["热门", "新歌", "周杰伦", "林俊杰", "陈奕迅", "经典老歌"]
        return [RecommendationSection(
            title: "快捷搜索",
            items: keywords.map {
                RecommendationItem(
                    title: $0, subtitle: "在\(source.displayName)中搜索“\($0)”",
                    song: nil, keyword: $0
                )
            }
        )]
    }
}
