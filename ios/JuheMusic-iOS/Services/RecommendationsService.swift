import Foundation

/// 推荐内容：一组 + 若干项。项要么是一首歌（可直接播），要么是一个关键词
///（点按后按关键词搜索——用于本地兜底内容，保证推荐区在任何情况下都有可点的东西）。
struct RecommendationItem: Identifiable {
    let id = UUID()
    var title: String
    var subtitle: String?
    var song: Song?
    var keyword: String?
}

struct RecommendationSection: Identifiable {
    let id = UUID()
    var title: String
    var items: [RecommendationItem]
}

/// 首页推荐服务。
/// 先调音源的推荐接口；接口不可用或返回空时，用本地快捷搜索兜底
///（明确标注为本地内容，不是服务器推荐）。
final class RecommendationsService: ObservableObject {
    @Published private(set) var sections: [RecommendationSection] = []
    @Published private(set) var isLoading = false

    func load(source: MusicSource, api: MusicSourceAPI) async {
        await MainActor.run { isLoading = true }
        defer { Task { await MainActor.run { isLoading = false } } }
        do {
            let remote = try await api.recommendations(source: source)
            let resolved = remote.isEmpty ? Self.localFallback(source: source) : remote
            await MainActor.run { self.sections = resolved }
        } catch {
            let fallback = Self.localFallback(source: source)
            await MainActor.run { self.sections = fallback }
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
