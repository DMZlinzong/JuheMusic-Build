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
    /// v21：最近一次加载的诊断（QQ 用户数据的逐项成败与服务端 code）。
    /// 首页推荐区底部小字显示——失败时不再像 v20 之前那样静默换成本地兜底、
    /// 用户和开发都看不到原因。
    @Published private(set) var lastDiagnostic: String?

    func load(source: MusicSource, session: MusicSession?, api: MusicSourceAPI) async {
        await MainActor.run { isLoading = true }
        defer { Task { await MainActor.run { isLoading = false } } }
        // v21：QQ 已登录直接走用户数据区，诊断逐项带回。
        if source == .qq, let session {
            let result = await api.qqUserSections(session: session)
            let resolved = result.sections.isEmpty
                ? Self.localFallback(source: source) : result.sections
            await MainActor.run {
                self.sections = resolved
                self.lastDiagnostic = result.diagnostic
            }
            return
        }
        do {
            let remote = try await api.recommendations(source: source, session: session)
            let resolved = remote.isEmpty ? Self.localFallback(source: source) : remote
            await MainActor.run {
                self.sections = resolved
                self.lastDiagnostic = source == .qq
                    ? "QQ 未登录，已显示本地快捷搜索（登录后自动加载每日推荐与我喜欢）"
                    : nil
            }
        } catch {
            let fallback = Self.localFallback(source: source)
            await MainActor.run {
                self.sections = fallback
                self.lastDiagnostic = source == .qq
                    ? "QQ 未登录，已显示本地快捷搜索（登录后自动加载每日推荐与我喜欢）"
                    : nil
            }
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
