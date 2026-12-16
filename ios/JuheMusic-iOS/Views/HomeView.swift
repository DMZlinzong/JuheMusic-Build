import SwiftUI
import UIKit

/// v116（iOS 16 兼容）：navigationDestination(item:/isPresented:) 是 iOS 17 API。
/// 17+ 走原 API、行为不变；16 回落隐藏 NavigationLink(isActive:) 等价实现。
private extension View {
    @ViewBuilder
    func navDestination<Item: Hashable, Destination: View>(
        item: Binding<Item?>,
        @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if #available(iOS 17, *) {
            navigationDestination(item: item, destination: destination)
        } else {
            background {
                NavigationLink(isActive: Binding(
                    get: { item.wrappedValue != nil },
                    set: { active in if !active { item.wrappedValue = nil } }
                )) {
                    if let value = item.wrappedValue {
                        destination(value)
                    } else {
                        EmptyView()
                    }
                } label: {
                    EmptyView()
                }
                .hidden()
            }
        }
    }

    @ViewBuilder
    func navDestination<Destination: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        if #available(iOS 17, *) {
            navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            background {
                NavigationLink(isActive: isPresented) {
                    destination()
                } label: {
                    EmptyView()
                }
                .hidden()
            }
        }
    }
}

/// 首页：搜索 + 推荐。自适应布局（iPhone 窄屏 / iPad 宽屏通用）：
/// - 窄屏（compact）：单列；推荐按钮用 AdaptiveRecommendationRow，
///   放不下时自动退成横向滚动，按钮永远可点——安卓折叠屏小屏上
///   “推荐按钮看不见”的问题，在 iOS 侧用这种方式避免；
/// - 宽屏（regular，iPad / 分屏大宽度）：推荐用自适应列数的网格，
///   内容居中、最大宽度限制在 720pt，保证横竖屏都好看。
struct HomeView: View {
    /// v43（ITEM W2）：当前是否停在首页标签（ContentView 传入；
    /// 三页常驻 ZStack 靠 opacity 切换、onAppear 不重触发——
    /// v38 下载页的教训——切回首页靠这个值的 onChange 兜底）。
    var isActiveTab: Bool = true
    @EnvironmentObject private var playback: PlaybackService
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var viewModel = HomeViewModel()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// v43（ITEM W2）：前台重验触发——App 回到前台时观察它。
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedRecommendationSong: Song?
    /// v22：歌单页路由（每日推荐 / 我喜欢整区打开 PlaylistDetailView）。
    @State private var playlistRoute: PlaylistRoute?
    /// v28（用户 11-29 11:32 追加）：英雄区「推荐」按钮的浮窗开关——
    /// 每日推荐 / 推荐歌单从首页正文撤出、收进这个浮窗（与安卓
    /// HomeRecommendations 浮层同构），数据与点按行为复用现有实现。
    @State private var showRecommendations = false
    /// v35（ITEM J）：网易云盘入口的页面开关与云盘共享快照
    /// （homeFeed 拉到的那一份，云盘页复用、不重复请求）。
    @State private var showCloudDrive = false
    @ObservedObject private var cloudStore = NeteaseCloudStore.shared
    /// v38（ITEM R4）：共享收藏态——播放页爱心翻转（乐观/回滚）
    /// 都经它落地，首页据此即时补丁收藏区（见 body 的 onChange）。
    @ObservedObject private var favoritesState = FavoritesState.shared
    /// v28（用户 11-29 11:37 追加）：首页收藏列表「定位正在播放」的
    /// 高亮行下标与未找到时的小字提示。
    @State private var highlightedFavoriteIndex: Int?
    @State private var favoriteLocateHint: String?
    /// v17：搜索框聚焦状态——聚焦中（或有关键词）时在搜索框右侧显示“取消”。
    @FocusState private var searchFocused: Bool
    /// v65（任务二）：「全部喜欢」板块内过滤状态——英雄区
    /// 「搜索」钮激活、过滤框输入；只过滤已喜欢列表（本地
    /// 计算），与顶部全网搜索栏互不相干。
    @State private var favoritesFilterActive = false
    /// v147 立、v152 持久化：第三方平台分类（概念版+
    /// 咪咕收藏筛选）。改 @AppStorage 落 UserDefaults：
    /// 同步/重拉/视图重建/冷启动都不重置，只用户点
    /// 按钮、或定位正在播放清过滤时改（见
    /// locateCurrentFavorite）。此前 @State 随视图
    /// 重建回 false，刷新循环里按钮蓝灰翻正是它。
    @AppStorage("juhe.home.favoritesThirdPartyOnly")
    private var favoritesThirdPartyOnly = false
    /// v152：上次已处理的会话身份签名——sessions
    /// onChange 只在身份变化时重拉（见 body）。
    @State private var lastSessionIdentity: String?
    @State private var favoritesFilterText = ""
    @FocusState private var favoritesFilterFocused: Bool

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("聚合音乐")
                .onChange(of: viewModel.keyword) { _ in
                    viewModel.searchKeywordChanged()
                }
                // v21 立、v152 订正：登录态身份变化（登录/
                // 退出/换号/换 provider）后自动重拉推荐；
                // 纯令牌轮换（咪咕 pacmtoken 每次响应回写
                // 会话）身份签名不变、不触发——此前任何
                // sessions 变化都全量 load，与轮换互为因果
                // 成自激循环。SessionStore 侧已不发布纯
                // 轮换，此处比对是第二道闸。真值表同
                // MusicSession.identitySignature。
                .onChange(of: sessionStore.sessions) { newSessions in
                    let identity = SessionStore.identitySignature(
                        of: newSessions
                    )
                    guard identity != lastSessionIdentity else {
                        return
                    }
                    lastSessionIdentity = identity
                    Task { await viewModel.loadRecommendations() }
                }
                .onAppear {
                    // 首帧记基线：冷启动同步走 .task 的
                    // loadRecommendations 一次，不靠 onChange。
                    if lastSessionIdentity == nil {
                        lastSessionIdentity =
                            SessionStore.identitySignature(
                                of: sessionStore.sessions
                            )
                    }
                }
                // v38（ITEM R4）：收藏态一变（播放页爱心乐观翻转、
                // 写失败回滚、或 load 后整份重建）就把「收藏歌曲」
                // 区与状态集对齐——首页列表与英雄区计数即时增/删，
                // 不再等下次全量刷新；load 后的重建与新区自洽、
                // reconcile 恒为空操作。
                .onChange(of: favoritesState.songs) { newLikes in
                    viewModel.recommendationsService
                        .reconcileFavorites(withLikes: newLikes)
                }
                // v43（ITEM W2）立、v44 订正、v45 缩窗：前台重验两路
                // 触发（每次都触发、仅 1 秒合并窗，见 RecommendationsService
                // .revalidateFavoritesIfStale）：
                // ① App 从原平台切回前台；② 在聚合内从别的标签切回
                // 首页。用户在原平台取消收藏后切回来，列表在短阈值
                // 外自动对齐，不用重启、不用下拉。
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        Task { await viewModel.revalidateFavorites() }
                    } else {
                        // v56：退后台/失去激活即停指纹快轮询（前台
                        // 专属机制，iOS 不允许后台轮询）；回前台时
                        // 上面的重验收尾会重新启轮询。
                        Task { await viewModel.stopFavoritesFastPoll() }
                    }
                }
                .onChange(of: isActiveTab) { active in
                    if active {
                        Task { await viewModel.revalidateFavorites() }
                    }
                }
                .task {
                    await viewModel.loadRecommendations()
                }
                .navDestination(item: $playlistRoute) { route in
                    PlaylistDetailView(title: route.title, songs: route.songs)
                }
                // v35（ITEM J）：网易云盘页（首页入口在收藏英雄区下方）。
                .navDestination(isPresented: $showCloudDrive) {
                    NeteaseCloudView()
                }
                // v28：推荐浮窗（每日推荐 + 推荐歌单），自带导航栈，
                // 浮窗内点歌单卡也能进歌单页。
                .sheet(isPresented: $showRecommendations) {
                    RecommendationsSheetView(viewModel: viewModel)
                }
        }
    }

    private var content: some View {
        // v28：ScrollViewReader 供收藏列表「定位正在播放」滚动用。
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // v16：搜索框改回顶部——系统 .searchable 在 iOS 26/27 的悬浮导航 UI
                    // 里会把搜索框渲染到底部（播放条上方），与用户要的布局相反。自定义
                    // TextField 放在 VStack 第一个，位置由顺序定死：标题 → 搜索框 →
                    // 音源切换 → 推荐/搜索结果；底部只留播放条 + 导航栏。
                    searchField
                    // v31：搜索改三源同搜分组展示，不再有单音源切换器
                    // （见 searchResultsSection）；非搜索态仍是推荐聚合。
                    if !viewModel.keyword.trimmingCharacters(in: .whitespaces).isEmpty {
                        searchResultsSection
                    } else {
                        recommendationsSection(proxy: proxy)
                    }
                }
                .padding()
                .frame(maxWidth: horizontalSizeClass == .regular ? 720 : .infinity)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            // v28：下拉刷新 = 显式强制刷新（绕过 10 分钟缓存 TTL）；
            // 平时切后台回来走缓存、不无条件重拉（用户 11-29 11:39）。
            .refreshable {
                await viewModel.loadRecommendations(force: true)
            }
            // v137：自定义背景（与推荐浮窗同图同效果）。
            .background { CustomBackgroundView() }
            // v144（用户 12-16 00:36 要求、00:38 定版）：定位钮
            // 做首页浮窗——悬浮在底部播放卡片上方、靠左。overlay
            // 挂在首页内容层，根层迷你播放卡在其正下方，故胶囊
            // 贴卡上方；不进滚动内容，滑动时常驻不折叠不消失。
            // 只在非搜索态且全部喜欢有歌时出现。
            .overlay(alignment: .bottomLeading) {
                if viewModel.keyword.trimmingCharacters(in: .whitespaces).isEmpty,
                   !allFavoriteSongs.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        if let favoriteLocateHint {
                            Text(favoriteLocateHint)
                                .font(.caption)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.72), in: Capsule())
                        }
                        Button {
                            locateCurrentFavorite(
                                songs: allFavoriteSongs, proxy: proxy
                            )
                        } label: {
                            // v146（用户 12-16 01:09 定版）：液态玻璃
                            // 全透明、只留图标不要字——去蓝色实底，
                            // 透明玻璃圆形小钮 + 细高光描边，图标
                            // 随背景明暗变色。
                            Image(systemName: "scope")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 48, height: 48)
                                .liquidGlassClear(in: Circle())
                                .overlay {
                                    Circle()
                                        .strokeBorder(
                                            LinearGradient(
                                                colors: [
                                                    .white.opacity(0.55),
                                                    .white.opacity(0.12)
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 0.8
                                        )
                                }
                                .shadow(
                                    color: .black.opacity(0.18),
                                    radius: 6, y: 2
                                )
                                .adaptiveBackgroundText()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("定位正在播放")
                    }
                    .padding(.leading, 16)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    /// v144：全部喜欢全量列表（未过滤），悬浮定位钮与定位逻辑共用。
    private var allFavoriteSongs: [Song] {
        let section = viewModel.recommendationsService.sections
            .first { $0.title == "收藏歌曲" }
        return section?.allSongs
            ?? section?.items.compactMap { $0.song } ?? []
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索歌曲、歌手", text: $viewModel.keyword)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !viewModel.keyword.isEmpty {
                    Button {
                        viewModel.keyword = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            // v17：点开搜索后要有退出搜索的按钮——聚焦中（或有关键词）时显示
            // “取消”：清关键词 + 收键盘，回推荐列表。× 只清文字，不收键盘。
            if searchFocused || !viewModel.keyword.isEmpty {
                Button("取消") {
                    viewModel.keyword = ""
                    searchFocused = false
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
        .adaptiveBackgroundText()
    }

    // MARK: - 搜索结果

    /// v31：已收藏判定集——用已加载的收藏数据（推荐服务「收藏歌曲」区
    /// 的完整合并列表），按 source+id 匹配（不用 Song 全字段 ==，避免
    /// 时长/专辑等字段差异导致漏判）。命中只标「已收藏」纯显示：
    /// iOS 没有收藏切换接口，不做假按钮（与 v27 收藏行的定版一致）。
    private var favoriteKeySet: Set<String> {
        let favorites = viewModel.recommendationsService.sections
            .first { $0.title == "收藏歌曲" }?.allSongs ?? []
        return Set(favorites.map { "\($0.source.rawValue)|\($0.id)" })
    }

    private func favoriteKey(_ song: Song) -> String {
        "\(song.source.rawValue)|\(song.id)"
    }

    /// v31（用户 2026-11-29 12:18 安卓截图定版）：搜索三平台同时搜、
    /// 按平台分组同屏——顶部「已加载 N 首」+「播放搜索结果」（按展示
    /// 顺序合并播放）；每组平台名 +「播放本列」+ 歌曲直列；单源失败

    /// 此前 v30 及更早是单音源分段切换 + 平铺一列，已按截图重构、
    /// 切换器删除。
    /// v34（ITEM 2，用户 12:59 定版）：三列在任何尺寸都同屏并排


    /// 数据其实三源都回了，截图「已加载 60 首」即证）。每列结果在
    /// 列内独立纵向滚动（本区给定高度，嵌在首页外层滚动里）；每列
    /// 恒渲染：有结果显结果、无结果显空、失败显原因小字、未开始显
    /// 搜索中，绝不整组消失。
    /// v113（V99-SPEC 1）：四列改两排两列（见下方网格注）。
    private var searchResultsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已加载 \(viewModel.totalSearchCount) 首")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await viewModel.playAllSearchResults(playback: playback) }
                } label: {
                    Label("播放搜索结果", systemImage: "play.fill")
                        .font(.subheadline)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .disabled(viewModel.totalSearchCount == 0)
            }
            // v150（用户追加定版）：严格匹配可播区上移
            // 到六列上方——搜索框下方先显严格匹配、再
            // 六列横滑，其余口径不变。真值表：有严格
            // 命中 → 区头下方先严格区、后六列；无命中
            // → 严格区整区不占位、直接六列（同 v147）。
            strictMatchSection
            // v134（用户 2026-12-14 拍板）：三列并排，
            // 网易/QQ/酷狗各一列（撤销 v113 两排两列，
            // 那是安卓小屏排法、用户没定过 iOS 这样排）。
            // v147：六列横滑（网易/QQ/酷狗/汽水/概念版/
            // 咪咕），每列定宽、列内独立纵滚。
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(
                        HomeViewModel.searchSourceOrder, id: \.self
                    ) { source in
                        searchGroupColumn(source)
                            .frame(width: 150, alignment: .leading)
                    }
                }
            }
            .frame(height: searchColumnsHeight)
            if !viewModel.isSearching, viewModel.totalSearchCount == 0,
               !viewModel.hasSearchError {
                Text("没有找到相关歌曲")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 8)
            }
        }
    }

    /// v147/v150：严格匹配可播区——搜索页六列上方
    /// （v150 上移）按搜索内容
    /// 严格匹配（歌名归一相等，或关键词同时含歌名+歌手）
    /// 各平台条目，标注免费/会员可播口径，点播走对应
    /// 平台。真值表：无严格命中 → 整区不显示；命中 →
    /// 逐条平台徽标+可播标注。
    private var strictMatches: [Song] {
        let keyword = viewModel.keyword
            .trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return [] }
        func norm(_ text: String) -> String {
            text.lowercased()
                .filter { !$0.isWhitespace && !$0.isPunctuation }
        }
        let key = norm(keyword)
        var out: [Song] = []
        for source in HomeViewModel.searchSourceOrder {
            for song in viewModel.searchGroups[source]?.songs ?? [] {
                let title = norm(song.title)
                let artist = norm(song.artist)
                if title == key
                    || (!title.isEmpty && !artist.isEmpty
                        && key.contains(title)
                        && key.contains(artist)) {
                    out.append(song)
                }
            }
        }
        return out
    }

    private func playableBadge(_ song: Song) -> String {
        switch song.source {
        case .kugouLite: return "免费VIP可播"
        case .migu: return "免费/试听可播"
        case .qishui: return "会员/免费可播"
        case .netease, .qq, .kugou: return "免费/会员可播"
        }
    }

    @ViewBuilder
    private var strictMatchSection: some View {
        let matches = strictMatches
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("严格匹配 · 可播放")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                ForEach(
                    Array(matches.enumerated()), id: \.offset
                ) { pair in
                    Button {
                        Task {
                            await playback.playQueue(
                                matches, startingAt: pair.offset)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pair.element.title)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(pair.element.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(pair.element.source.displayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(playableBadge(pair.element))
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
        }
    }

    /// 搜索区总高：屏幕高约六成，夹在 360–560 之间——搜索框、
    /// 区头、迷你卡与标签栏之外尽量多给结果区，小屏也不溢出。
    private var searchColumnsHeight: CGFloat {
        min(560, max(360, UIScreen.main.bounds.height * 0.58))
    }

    /// 搜索分组一格：组头（平台名 + 播放本列 + 展开/收起）+ 状态
    /// （加载/失败/无结果）或格内独立滚动的歌曲列。点行以本格
    /// 当前可见列表为队列、从该首开始播。
    /// v113（V99-SPEC 1）：收起只显示前 20 首；展开显示全部
    /// 已拉结果（首次展开触发 searchAll 翻页拉全量，在途显
    /// 转圈、失败显小字保留前 20 首）。展开按钮只在可能有
    /// 更多时出现（首面满 20 首或已拉过全量）。
    private func searchGroupColumn(_ source: MusicSource) -> some View {
        let state = viewModel.searchGroups[source]
        let songs = state?.songs ?? []
        let expanded = state?.expanded == true
        let displayed = expanded ? songs : Array(songs.prefix(20))
        let canExpand = songs.count >= 20 || state?.loadedAll == true
        return VStack(alignment: .leading, spacing: 8) {
            // v134：三列窄列组头分两行——平台名一行，
            // 播放本列/展开一行，窄列不溢出不截断按钮。
            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayName)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                HStack(spacing: 6) {
                Button {
                    Task { await viewModel.playSearchGroup(source, playback: playback) }
                } label: {
                    Label("播放本列", systemImage: "play.fill")
                        .font(.caption2)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .disabled(songs.isEmpty)
                if state?.isLoadingAll == true {
                    ProgressView()
                        .controlSize(.mini)
                } else if canExpand {
                    Button {
                        viewModel.toggleSearchExpand(source)
                    } label: {
                        Label(
                            expanded ? "收起" : "展开",
                            systemImage: expanded
                                ? "chevron.up" : "chevron.down"
                        )
                        .font(.caption2)
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
                }
            }
            if let expandError = state?.expandErrorText {
                Text("展开失败：\(expandError)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state == nil || state?.isLoading == true {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("搜索中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            } else if let errorText = state?.errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            } else if songs.isEmpty {
                Text("暂无结果")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(displayed) { song in
                            SearchSongColumnRow(
                                song: song,
                                isPlaying: playback.currentSong == song,
                                isFavorite: favoriteKeySet.contains(favoriteKey(song))
                            ) {
                                Task {
                                    await viewModel.playSearchResult(
                                        song, in: displayed, playback: playback
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 推荐

    /// v27（用户 11-29 11:12 指令）：首页按安卓版截图重排——搜索框下
    /// 先副标题、「全部喜欢」英雄区、收藏歌曲直列（诊断行原在最底部，
    /// v114 正式版已删渲染）。
    /// v28（用户 11-29 11:32/11:33 两次追加纠正）：每日推荐 / 推荐歌单
    /// 从正文撤出、收进英雄区「推荐」按钮的浮窗（RecommendationsSheetView）；
    /// 「收藏歌单」分区整个取消（首页不再有此分区）；收藏歌曲是三平台
    /// 按收藏时间交错合并的单一列表（新收藏在前，homeFeed 合并，
    /// 对标安卓 FavoriteTime），不按平台分组。正文只剩：副标题 →
    /// 英雄区 → 合并收藏直列。无收藏区时（本地兜底）其余区
    /// 原样渲染（快捷搜索）。
    private func recommendationsSection(proxy: ScrollViewProxy) -> some View {
        let service = viewModel.recommendationsService
        let favoritesSection = service.sections.first { $0.title == "收藏歌曲" }
        let favorites = favoritesSection?.allSongs
            ?? favoritesSection?.items.compactMap { $0.song } ?? []
        return VStack(alignment: .leading, spacing: 20) {
            // 安卓版页眉副标题（大标题「聚合音乐」已在导航栏，不重复）。
            Text("你的音乐，都在这里")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .adaptiveBackgroundText()
            if service.isLoading && service.sections.isEmpty {
                ProgressView("加载中…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 40)
            }
            if let favoritesSection {
                // v65（任务二）：过滤激活时英雄区计数与下方
                // 列表同吃过滤后的列表（本地过滤、无网络）。
                let visibleFavorites = filteredFavorites(favorites)
                favoritesHero(songs: visibleFavorites)
                if favoritesFilterActive {
                    favoritesFilterField
                }
                // v65（任务一）：后台对账失败提示（如 QQ 待定
                // 删除超时回滚）在英雄区下方同样展示一处。
                if let failureNotice = favoritesState.failureNotice {
                    Text(failureNotice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                cloudDriveEntry
                favoritesListBlock(
                    section: favoritesSection,
                    songs: visibleFavorites, proxy: proxy
                )
            } else {
                ForEach(service.sections) { section in
                    sectionBlock(section)
                }
            }
            // v114（正式版清理）：首页底部诊断行已删
            //（RecommendationsService.lastDiagnostic 内部
            // 照常拼装落盘，正式版 UI 不再渲染，见
            // V114-NOTES）。
        }
    }

    /// 通用分区渲染（卡片网格 / 横向芯片行 + 「全部 >」+ 拉空提示）：
    /// v28 起正文只在本地兜底时用它；推荐浮窗的推荐歌单区同款渲染
    /// 在 RecommendationsSheetView 内（点按走浮窗自己的路由）。
    private func sectionBlock(_ section: RecommendationSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(section.title)
                    .font(.headline)
                    .adaptiveBackgroundText()
                Spacer()
                // v22：整区有歌时给「全部 >」入口打开歌单页。
                let sectionSongs = section.allSongs
                    ?? section.items.compactMap { $0.song }
                if !sectionSongs.isEmpty {
                    Button {
                        playlistRoute = PlaylistRoute(
                            title: section.title, songs: sectionSongs
                        )
                    } label: {
                        HStack(spacing: 2) {
                            Text("全部")
                            Image(systemName: "chevron.right")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            if horizontalSizeClass == .regular {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 160), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(section.items) { item in
                        RecommendationCard(item: item) {
                            handleRecommendationTap(item, in: section)
                        }
                    }
                }
            } else {
                AdaptiveRecommendationRow(items: section.items) {
                    handleRecommendationTap($0, in: section)
                }
            }
            // v25（审计 E）：歌单拉空提示就地显示在被点分区正下方。
            if section.title == "推荐歌单",
               let notice = viewModel.playlistNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// v27：收藏英雄区，镜像安卓版「全部喜欢」——caps 小标签、大标题、
    /// 总数、平台分项、动作行（播放全部 / 搜索 / 推荐）。

    /// v90：酷狗二期同步已通，分项补酷狗（网易云 / QQ音乐 /

    private func favoritesHero(songs: [Song]) -> some View {
        let neteaseCount = songs.filter { $0.source == .netease }.count
        let qqCount = songs.filter { $0.source == .qq }.count
        let kugouCount = songs.filter { $0.source == .kugou }.count
        let qishuiCount = songs.filter { $0.source == .qishui }.count
        let kglCount = songs.filter { $0.source == .kugouLite }.count
        let mgCount = songs.filter { $0.source == .migu }.count
        return VStack(alignment: .leading, spacing: 8) {
            Text("YOUR FAVORITES")
                .font(.caption)
                .fontWeight(.semibold)
                .tracking(2)
                .foregroundStyle(.secondary)
            Text("全部喜欢")
                .font(.largeTitle)
                .fontWeight(.bold)
            Text("\(songs.count) 首歌曲")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("网易云：\(neteaseCount) 首 · QQ音乐：\(qqCount) 首 · 酷狗：\(kugouCount) 首 · 汽水：\(qishuiCount) 首 · 概念版：\(kglCount) 首 · 咪咕：\(mgCount) 首")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button {
                    Task { await playback.playQueue(songs, startingAt: 0) }
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(songs.isEmpty)

                // 「搜索」：v65（任务二，用户定版）改板块内
                // 过滤——全部喜欢里的搜索只过滤已喜欢歌曲，
                // 搜全网只有最顶上的搜索栏。此前点它只是聚
                // 焦顶部全网搜索框（searchFocused = true），
                // 与用户口径相反，已废止。
                Button {
                    favoritesFilterActive = true
                    favoritesFilterFocused = true
                } label: {
                    Label("搜索", systemImage: "magnifyingglass")
                }
                .buttonStyle(.bordered)

                // 「推荐」：v28 改开浮窗（每日推荐 + 推荐歌单收进
                // RecommendationsSheetView），不再滚锚点——两区已
                // 从首页正文撤出（用户 11-29 11:32 追加要求）。
                Button {
                    showRecommendations = true
                } label: {
                    Label("推荐", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)

                // v147：第三方平台分类按钮（概念版+咪咕）。
                // v150：buttonStyle 三元两分支异型
                // （BorderedProminent/Bordered）类型推断
                // 失败，改 if/else 分支各套样式（同 v148
                // 修复口径）。真值表：开 → prominent 高亮；
                // 关 → bordered 普通，动作不变。
                if favoritesThirdPartyOnly {
                    Button {
                        favoritesThirdPartyOnly.toggle()
                    } label: {
                        Label(
                            "第三方平台",
                            systemImage: "square.grid.2x2")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        favoritesThirdPartyOnly.toggle()
                    } label: {
                        Label(
                            "第三方平台",
                            systemImage: "square.grid.2x2")
                    }
                    .buttonStyle(.bordered)
                }

            }
            .padding(.top, 4)
        }
        .adaptiveBackgroundText()
    }

    /// v65（任务二）：全部喜欢的板块内过滤输入框——样式沿
    /// 用顶部搜索框（圆角灰底 + 放大镜 + × 清字 + 「取
    /// 消」收起），输入即过滤下方合并喜欢列表（本地计算、
    /// 不发网络请求）；「取消」清空并恢复全列表。
    private var favoritesFilterField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("在全部喜欢中搜索", text: $favoritesFilterText)
                    .focused($favoritesFilterFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !favoritesFilterText.isEmpty {
                    Button {
                        favoritesFilterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Button("取消") {
                favoritesFilterText = ""
                favoritesFilterActive = false
                favoritesFilterFocused = false
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        }
    }

    /// v65（任务二）：全部喜欢的本地过滤——标题 / 歌手包
    /// 含关键词（不区分大小写）即命中；未激活或关键词为
    /// 空时返回原列表。
    private func filteredFavorites(_ songs: [Song]) -> [Song] {
        let categorized = favoritesThirdPartyOnly
            ? songs.filter {
                $0.source == .kugouLite || $0.source == .migu
            }
            : songs
        guard favoritesFilterActive else { return categorized }
        let query = favoritesFilterText
            .trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return categorized }
        return categorized.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.artist.localizedCaseInsensitiveContains(query)
        }
    }

    /// v35（ITEM J）：网易云盘入口——与收藏区同级，放在英雄区
    /// 正下方。未登录网易时只显示「登录网易云后可见」、不可点；
    /// 已登录点开进云盘页（歌曲可点播，取址走网易正路）。
    private var cloudDriveEntry: some View {
        let loggedIn = sessionStore.session(for: .netease) != nil
            && sessionStore.isLoggedIn(.netease)
        let subtitle: String = loggedIn
            ? (cloudStore.loaded ? "\(cloudStore.songs.count) 首歌曲" : "点开查看云盘歌曲")
            : "登录网易云后可见"
        let row = HStack(spacing: 12) {
            Image(systemName: "cloud.fill")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.red, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text("网易云盘")
                    .font(.body)
                    .fontWeight(.medium)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if loggedIn {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        return Group {
            if loggedIn {
                Button { showCloudDrive = true } label: { row }
                    .buttonStyle(.plain)
            } else {
                row
            }
        }
    }

    /// v27：收藏歌曲直列 + 未登录占位行（原样保留）。
    /// 点行以合并收藏为队列、从该首开始播（与歌单页点行一致）。
    /// v28：列表上方工具行加「定位正在播放」。
    /// v32（用户 11-29 12:34 追加）：改**全量内联显示** — 不再只预览
    /// 前 20 首、其余收进「全部 >」二级页：合并收藏完整列表直接铺在
    /// 首页，行走 LazyVStack 懒加载（一千多首不一次性全实例化）；
    /// 「全部 >」入口删除；原分区标题行整行删掉 — 英雄区「全部喜欢」
    /// 已是本区标题，且合并列表不该挂任何单个平台名（真机截图里标题
    /// 曾挂着单个平台名、底下却是别平台的歌，名不副实）。
    /// 「定位正在播放」在全量列表上继续可用（任意位置都滚得到）。
    private func favoritesListBlock(
        section: RecommendationSection, songs: [Song], proxy: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // v144（用户 00:38 定版）：工具行定位钮撤销——定位
            // 只留播放卡上方靠左的首页浮窗胶囊，不随滑动折叠；
            // 未找到提示同样只在浮窗气泡显示。
            ForEach(section.items.filter { $0.isPlaceholder }) { item in
                Text(item.title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            // v32：全量渲染走 LazyVStack — 行身份与滚动锚点都用下标
            // （唯一且稳定，合并列表里同 id 重复条目也不会撞身份）。
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(Array(songs.enumerated()), id: \.offset) { pair in
                    FavoriteSongRow(
                        song: pair.element,
                        isPlaying: playback.currentSong.map { $0.source == pair.element.source && $0.id == pair.element.id } ?? false
                    ) {
                        Task { await playback.playQueue(songs, startingAt: pair.offset) }
                    }
                    .id(pair.offset)
                    .background(
                        highlightedFavoriteIndex == pair.offset
                            ? Color.accentColor.opacity(0.18)
                            : Color.clear
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    /// 首页收藏列表的定位逻辑（v28 立、v144 补全）。
    /// 真值表（当前曲 × 列表状态 → 动作）：
    /// 无当前曲 → 提示「当前没有正在播放」，不滚动；
    /// 当前曲不在全部喜欢 → 提示「当前歌曲不在收藏列表」，不滚动；
    /// 当前曲在全部喜欢且可见 → 滚动居中 + 高亮该行；
    /// 当前曲在全部喜欢但被板块内过滤藏住 → 先清过滤，
    /// 等列表恢复全量后滚动居中 + 高亮（下标按全量计）；
    /// 四平台统一按 source+id 匹配（同名不同平台不误定位）。
    private func locateCurrentFavorite(songs: [Song], proxy: ScrollViewProxy) {
        guard let current = playback.currentSong else {
            showFavoriteLocateHint("当前没有正在播放")
            return
        }
        guard let index = songs.firstIndex(where: {
            $0.source == current.source && $0.id == current.id
        }) else {
            showFavoriteLocateHint("当前歌曲不在收藏列表")
            return
        }
        favoriteLocateHint = nil
        let visible = filteredFavorites(songs)
        let wasFiltered = visible.count != songs.count
        if wasFiltered {
            favoritesFilterText = ""
            favoritesFilterActive = false
            favoritesFilterFocused = false
            favoritesThirdPartyOnly = false
        }
        highlightedFavoriteIndex = index
        Task {
            // 清过滤后等一帧让全量行身份落位再滚动，
            // 否则 scrollTo 找不到目标下标。
            if wasFiltered {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            withAnimation {
                proxy.scrollTo(index, anchor: .center)
            }
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if highlightedFavoriteIndex == index {
                highlightedFavoriteIndex = nil
            }
        }
    }

    private func showFavoriteLocateHint(_ text: String) {
        favoriteLocateHint = text
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if favoriteLocateHint == text { favoriteLocateHint = nil }
        }
    }

    private func handleRecommendationTap(
        _ item: RecommendationItem, in section: RecommendationSection
    ) {
        // v23：占位行（登录后可见）点按无动作。
        if item.isPlaceholder { return }
        // v23：推荐歌单项——现拉该歌单的歌再打开歌单页。
        if let ref = item.playlist {
            Task {
                let songs = await viewModel.fetchPlaylistSongs(ref)
                if !songs.isEmpty {
                    playlistRoute = PlaylistRoute(title: ref.title, songs: songs)
                }
            }
            return
        }
        if item.song != nil {
            // v22：整区是歌单（每日推荐/我喜欢）——点芯片/卡片先打开歌单页，
            // 在歌单页里点行或「播放全部」才入队播放（网易云同款路径）。
            // v23：收藏歌曲区用完整列表（allSongs），不止显示的那几十项。
            let songs = section.allSongs ?? section.items.compactMap { $0.song }
            if !songs.isEmpty {
                playlistRoute = PlaylistRoute(title: section.title, songs: songs)
                return
            }
        }
        if let keyword = item.keyword {
            viewModel.keyword = keyword
            viewModel.searchKeywordChanged()
        }
    }
}

/// v28（用户 11-29 11:32 追加）：推荐浮窗——每日推荐 + 推荐歌单从
/// 首页正文撤出后收进这里。数据线复用 RecommendationsService.sections
/// （经 HomeViewModel 转发变更通知，加载完成浮窗内也会刷新）。
/// v30（用户 11-29 12:09 截图定版）：浮窗按安卓推荐页重排——**按平台

/// 推荐接口、不出现），平台名打头，栏内依次「每日推荐 查看全部 ›」
/// （预览 4 张歌卡）+「推荐歌单 查看全部 ›」（预览 4 张歌单卡）。
/// 宽屏（regular：横屏 / iPad）两栏并排，窄屏（竖屏手机）上下堆叠。
/// v136（用户 12-14 23:38 定版）：三板块堆叠改为顶部三胶囊按钮
/// 切换，一次只显示选中平台一页（默认网易云），切换不重拉。
/// v145（用户 12-16 00:51 定版）：选中平台页内改左右两列——
/// 左推荐歌曲、右推荐歌单，各自独立滚动（原上下堆叠撤销）；
/// 顶部四按钮（网易云/QQ音乐/酷狗/汽水）切换平台不变。
/// 查看全部：每日推荐跳该平台整份每日歌曲的歌单页；推荐歌单跳该平台
/// 全部歌单卡列表页。点歌播放（以该平台每日歌曲为队列）、点歌单卡
/// 现拉歌曲进歌单页，行为保持。此前 v28 的合并双区渲染（整区直列 +
/// 横向芯片行）撤销。某平台未登录时该栏对应区显示未登录占位行
/// （homeFeed 的占位项），不整栏消失。
/// 浮窗自带 NavigationStack，歌单页在浮窗内推进，不干扰首页路由。
struct RecommendationsSheetView: View {
    @ObservedObject var viewModel: HomeViewModel
    @EnvironmentObject private var playback: PlaybackService
    @Environment(\.dismiss) private var dismiss
    @State private var sheetRoute: SheetRoute?
    /// v136（用户 12-14 23:38 定版，车机版视频参照）：推荐页改
    /// 平台按钮切换——顶部「网易云 / QQ音乐 / 酷狗」三胶囊，
    /// 点哪个只显示该平台的每日推荐+推荐歌单；默认网易云。
    /// 切换只换视图分组、不重新拉取（homeFeed 数据已在内存）。
    @State private var selectedSource: MusicSource = .netease
    /// v35（ITEM B）：浮窗内的播放页开关——点浮窗底部迷你卡在
    /// 浮窗内再套一层呈示打开 PlayerView（根层卡片不动）。
    @State private var sheetShowPlayer = false

    /// 浮窗内路由：整份歌曲页（每日推荐查看全部 / 点歌单卡拉到的歌）
    /// 与某平台全部歌单卡列表页（推荐歌单查看全部）。
    private enum SheetRoute: Hashable {
        case songs(PlaylistRoute)
        case playlists(source: MusicSource, title: String)
    }

    /// 一个平台的推荐栏数据：从合并区按 source 拆出（数据线不改，
    /// 只在视图层分组）。占位项按 displaySourceTag 归栏。
    private struct PlatformGroup {
        var source: MusicSource
        var dailySongs: [Song]
        var dailyPlaceholder: RecommendationItem?
        var playlistItems: [RecommendationItem]
        var playlistPlaceholder: RecommendationItem?
    }

    private var dailySection: RecommendationSection? {
        viewModel.recommendationsService.sections.first { $0.title == "每日推荐" }
    }

    private var playlistSection: RecommendationSection? {
        viewModel.recommendationsService.sections.first { $0.title == "推荐歌单" }
    }

    /// v136：三平台恒建组（按钮页口径）——某平台无数据时
    /// 该页显示空态文案，不再像 v134 那样整栏不出现；
    /// 酷狗未登录/拉取失败点进酷狗页看到空态，不报错。
    private var groups: [PlatformGroup] {
        let sources: [MusicSource] = [.netease, .qq, .kugou, .qishui]
        return sources.map { source in
            PlatformGroup(
                source: source,
                dailySongs: dailySection?.items
                    .compactMap { $0.song }
                    .filter { $0.source == source } ?? [],
                dailyPlaceholder: dailySection?.items.first {
                    $0.isPlaceholder && $0.displaySourceTag == source.displayName
                },
                playlistItems: playlistSection?.items
                    .filter { $0.playlist?.source == source } ?? [],
                playlistPlaceholder: playlistSection?.items.first {
                    $0.isPlaceholder && $0.displaySourceTag == source.displayName
                }
            )
        }
    }

    var body: some View {
        // v35（ITEM B）：sheet 会盖住根层的迷你播放卡——浮窗自己
        // 在底部常驻同一张 MiniPlayerBar（同组件、同 PlaybackService）。
        // 卡放在 NavigationStack 之外：浮窗内推歌单页时导航栈换页、
        // 卡不跟着走，始终留在浮窗底部；无歌时卡自带零高度。
        VStack(spacing: 0) {
            NavigationStack {
                sheetContent
            }
            MiniPlayerBar(showPlayer: $sheetShowPlayer)
                .padding(.top, 8)
        }
        // v137：推荐浮窗与首页同背景同效果。
        .background { CustomBackgroundView() }
        .fullScreenCover(isPresented: $sheetShowPlayer) {
            PlayerView()
        }
    }

    /// v136 平台胶囊按钮行（浮窗顶部常驻，滚动不带走）。
    /// 真值表（选中态 × 数据态 → 页面）：
    /// - 选中网易云 → 只显网易组（每日推荐+推荐歌单）；
    /// - 选中 QQ音乐 → 只显 QQ 组；
    /// - 选中酷狗   → 只显酷狗组；
    /// - 选中组每日/歌单皆空且无占位 → 空态文案，不报错；
    /// - 切换不触发拉取，只换 selectedSource 重组视图。
    private var platformPicker: some View {
        HStack(spacing: 10) {
            ForEach([MusicSource.netease, .qq, .kugou, .qishui], id: \.self) { source in
                let selected = selectedSource == source
                Button {
                    selectedSource = source
                } label: {
                    Text(platformButtonTitle(source))
                        .font(.subheadline)
                        .fontWeight(selected ? .semibold : .regular)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(
                            Capsule().fill(
                                selected
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.15)
                            )
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private func platformButtonTitle(_ source: MusicSource) -> String {
        switch source {
        case .netease: return "网易云"
        case .qq: return "QQ音乐"
        case .kugou: return "酷狗"
        case .qishui: return "汽水"
        case .kugouLite: return "概念版"
        case .migu: return "咪咕"
        }
    }

    private var selectedGroup: PlatformGroup? {
        groups.first { $0.source == selectedSource }
    }

    private var sheetContent: some View {
        VStack(spacing: 0) {
            platformPicker
            // v145（用户 12-16 00:51 定版）：推荐页改左右两列——
            // 左列推荐歌曲、右列推荐歌单，两列各自独立滚动，
            // 不再上下堆叠共用一个 ScrollView。顶部四按钮切换
            // 平台不变。真值表（数据态 → 页面）：
            // - 加载中且无数据 → 居中 ProgressView；
            // - 选中组双列皆空且无占位 → 居中空态文案；
            // - 只有一列有数据 → 该列出卡、另一列占位/空态，
            //   两列宽度各半不塌陷；
            // - 切换平台只换 selectedSource，两列同步换组。
            if viewModel.recommendationsService.isLoading,
               dailySection == nil, playlistSection == nil {
                ProgressView("加载推荐…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let group = selectedGroup {
                if group.dailySongs.isEmpty,
                   group.playlistItems.isEmpty,
                   group.dailyPlaceholder == nil,
                   group.playlistPlaceholder == nil {
                    Text("暂时没有\(group.source.displayName)推荐内容")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    groupColumns(group)
                }
            }

            if let notice = viewModel.playlistNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
        }
            .navigationTitle("推荐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .navDestination(item: $sheetRoute) { route in
                switch route {
                case .songs(let playlistRoute):
                    PlaylistDetailView(
                        title: playlistRoute.title, songs: playlistRoute.songs
                    )
                case .playlists(let source, let title):
                    PlaylistCardsPageView(
                        title: title,
                        items: playlistSection?.items.filter {
                            $0.playlist?.source == source
                        } ?? [],
                        viewModel: viewModel
                    )
                }
            }
    }

    /// v145（用户 12-16 00:51 定版）：选中平台页左右两列——
    /// 左列推荐歌曲（每日推荐全量）、右列推荐歌单（全量），
    /// 各列区头常驻、卡片区各自独立滚动；不再只预览 4 张。
    /// 「查看全部」入口保留（左跳整份歌曲页、右跳全部歌单卡页）。
    /// 点歌以该平台每日歌曲为队列播放、点歌单卡现拉进详情，
    /// 口径与 v136 上下排一致。平台名由顶部胶囊指示不重复。
    private func groupColumns(_ group: PlatformGroup) -> some View {
        HStack(alignment: .top, spacing: 12) {
            dailyColumn(group)
            Divider()
            playlistColumn(group)
        }
        .padding(.horizontal)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 左列：推荐歌曲。区头固定、卡片独立滚动。
    private func dailyColumn(_ group: PlatformGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            areaHeader("推荐歌曲", showAll: !group.dailySongs.isEmpty) {
                sheetRoute = .songs(PlaylistRoute(
                    title: "每日推荐 · \(group.source.displayName)",
                    songs: group.dailySongs
                ))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let placeholder = group.dailyPlaceholder {
                        placeholderRow(placeholder)
                    }
                    if group.dailySongs.isEmpty,
                       group.dailyPlaceholder == nil {
                        Text("暂时没有推荐歌曲")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .adaptiveBackgroundText()
                    }
                    ForEach(
                        Array(group.dailySongs.enumerated()),
                        id: \.element.id
                    ) { pair in
                        RecommendationCard(item: RecommendationItem(
                            title: pair.element.title,
                            subtitle: pair.element.artist,
                            song: pair.element, keyword: nil
                        )) {
                            Task {
                                await playback.playQueue(
                                    group.dailySongs, startingAt: pair.offset
                                )
                            }
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 右列：推荐歌单。区头固定、卡片独立滚动。
    private func playlistColumn(_ group: PlatformGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            areaHeader("推荐歌单", showAll: !group.playlistItems.isEmpty) {
                sheetRoute = .playlists(
                    source: group.source,
                    title: "推荐歌单 · \(group.source.displayName)"
                )
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let placeholder = group.playlistPlaceholder {
                        placeholderRow(placeholder)
                    }
                    if group.playlistItems.isEmpty,
                       group.playlistPlaceholder == nil {
                        Text("暂时没有推荐歌单")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .adaptiveBackgroundText()
                    }
                    ForEach(group.playlistItems) { item in
                        RecommendationCard(item: item) {
                            handlePlaylistTap(item)
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 区头：「标题 查看全部 ›」（安卓同款文案）；无内容时不给入口。
    private func areaHeader(
        _ title: String, showAll: Bool, onAll: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(title)
                .font(.headline)
            Spacer()
            if showAll {
                Button(action: onAll) {
                    HStack(spacing: 2) {
                        Text("查看全部")
                        Image(systemName: "chevron.right")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .adaptiveBackgroundText()
    }

    /// 未登录占位行（与首页既有占位风格一致：次级色文字，点按无动作）。
    private func placeholderRow(_ item: RecommendationItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .adaptiveBackgroundText()
    }

    private func handlePlaylistTap(_ item: RecommendationItem) {
        if item.isPlaceholder { return }
        guard let ref = item.playlist else { return }
        Task {
            let songs = await viewModel.fetchPlaylistSongs(ref)
            if !songs.isEmpty {
                sheetRoute = .songs(PlaylistRoute(title: ref.title, songs: songs))
            }
        }
    }
}

/// v30：推荐歌单「查看全部」页——某平台全部推荐歌单卡直列，点卡
/// 现拉歌曲进歌单页（与浮窗主页同行为），拉空提示就地显示。
private struct PlaylistCardsPageView: View {
    var title: String
    var items: [RecommendationItem]
    @ObservedObject var viewModel: HomeViewModel
    @State private var route: PlaylistRoute?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(items) { item in
                    RecommendationCard(item: item) {
                        handleTap(item)
                    }
                }
                if items.isEmpty {
                    Text("暂时没有推荐歌单")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 40)
                }
                if let notice = viewModel.playlistNotice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // v138：背景全页面应用——歌单卡列表页同背景。
        .background { CustomBackgroundView() }
        .navDestination(item: $route) { route in
            PlaylistDetailView(title: route.title, songs: route.songs)
        }
    }

    private func handleTap(_ item: RecommendationItem) {
        if item.isPlaceholder { return }
        guard let ref = item.playlist else { return }
        Task {
            let songs = await viewModel.fetchPlaylistSongs(ref)
            if !songs.isEmpty {
                route = PlaylistRoute(title: ref.title, songs: songs)
            }
        }
    }
}

/// v22：歌单页路由参数（每日推荐 / 我喜欢整区共用一页）。
struct PlaylistRoute: Hashable {
    var title: String
    var songs: [Song]
}

/// v22：歌单页，按网易云「我喜欢的音乐」页样式：红色圆钮 + 播放全部 +
/// 「N首 · 大于X小时」，行 = 封面 + 标题 + 歌手 - 专辑，点行入队从该首播。
/// 与参考图的差异：行上的 VIP/超清母带标签与行尾 ⋮ 菜单没有数据/功能支撑
/// （Song 模型不带版权与音质标签，也没有逐行菜单功能），不造假、不放。
struct PlaylistDetailView: View {
    var title: String
    var songs: [Song]
    @EnvironmentObject private var playback: PlaybackService
    /// v28：「定位正在播放」的高亮行与未找到提示（短暂显示）。
    @State private var highlightedIndex: Int?
    @State private var locateHint: String?

    private var totalDuration: TimeInterval {
        songs.reduce(0) { $0 + $1.duration }
    }

    /// 「958首 · 大于5小时」同款副标题；总时长算不出（时长未知）时只报首数。
    private var subtitleText: String {
        var text = "\(songs.count)首"
        if totalDuration > 0 {
            let hours = totalDuration / 3600
            if hours >= 1 {
                text += " · 大于\(Int(hours))小时"
            } else {
                text += " · 共\(max(1, Int(totalDuration / 60)))分钟"
            }
        }
        return text
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                playAllHeader(proxy: proxy)
                if let locateHint {
                    Text(locateHint)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                Divider()
                List {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { pair in
                        let song = pair.element
                        let isCurrent = playback.currentSong == song
                        Button {
                            Task { await playback.playQueue(songs, startingAt: pair.offset) }
                        } label: {
                        HStack(spacing: 12) {
                            SongCoverView(song: song, size: 52, cornerRadius: 8)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(song.title)
                                    .font(.body)
                                    .fontWeight(isCurrent ? .semibold : .regular)
                                    .lineLimit(1)
                                Text(artistLine(of: song))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if isCurrent {
                                Image(systemName: "waveform")
                                    .foregroundStyle(.red)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(pair.offset)
                    .listRowBackground(
                        highlightedIndex == pair.offset
                            ? Color.accentColor.opacity(0.22)
                            : Color.secondary.opacity(0.12)
                    )
                    .adaptiveBackgroundText()
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        // v138：背景全页面应用——歌单页同背景。
        .background { CustomBackgroundView() }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func playAllHeader(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 14) {
            Button {
                Task { await playback.playQueue(songs, startingAt: 0) }
            } label: {
                Image(systemName: "play.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.red, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(songs.isEmpty)
            VStack(alignment: .leading, spacing: 3) {
                Text("播放全部")
                    .font(.title3)
                    .fontWeight(.semibold)
                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // v28：「定位正在播放」——按 source+id 找当前曲，滚动到
            // 该行并短暂高亮；不在本页列表里给小字提示，不无反应。
            Button {
                locateCurrent(proxy: proxy)
            } label: {
                Label("定位正在播放", systemImage: "scope")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .disabled(songs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .adaptiveBackgroundText()
    }

    private func locateCurrent(proxy: ScrollViewProxy) {
        guard let current = playback.currentSong,
              let index = songs.firstIndex(where: {
                  $0.source == current.source && $0.id == current.id
              }) else {
            locateHint = "当前歌曲不在此列表"
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                locateHint = nil
            }
            return
        }
        locateHint = nil
        withAnimation {
            proxy.scrollTo(index, anchor: .center)
        }
        highlightedIndex = index
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if highlightedIndex == index { highlightedIndex = nil }
        }
    }

    /// 参考图行副标题格式：歌手 - 专辑（无专辑时只显示歌手）。
    private func artistLine(of song: Song) -> String {
        if let album = song.album, !album.isEmpty {
            return "\(song.artist) - \(album)"
        }
        return song.artist
    }
}

/// 推荐按钮行：优先一行排开；放不下时自动退成横向滚动。
/// ViewThatFits 按顺序试子视图，第一个能放下的胜出——按钮在任何宽度下
/// 都不会被裁掉看不见（安卓折叠屏小屏问题的 iOS 解法）。
struct AdaptiveRecommendationRow: View {
    var items: [RecommendationItem]
    var onSelect: (RecommendationItem) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    RecommendationChip(item: item) { onSelect(item) }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        RecommendationChip(item: item) { onSelect(item) }
                    }
                }
            }
        }
    }
}

/// 推荐小卡片（宽屏网格用）。
struct RecommendationCard: View {
    var item: RecommendationItem
    var onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                // v23：来源标签（双平台聚合后每项标明出自哪个平台）。
                if let tag = item.displaySourceTag {
                    Text(tag)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        // v137：文字随脚下背景明暗变色（按行采样）。
        .adaptiveBackgroundText()
    }
}

/// 推荐小芯片（窄屏横向行用）。
/// v23：标题下加一行小号来源标签（QQ音乐/网易云音乐），双平台聚合后
/// 不标来源分不清哪首歌出自哪个平台。
struct RecommendationChip: View {
    var item: RecommendationItem
    var onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline)
                    .lineLimit(1)
                if let tag = item.displaySourceTag {
                    Text(tag)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        // v137：文字随脚下背景明暗变色（按行采样）。
        .adaptiveBackgroundText()
    }
}

/// v138：统一歌曲封面（行/播放卡共用）。加载走
/// song.resolvedCoverURL（http 升 https 防 ATS 挡，
/// 12-15 真机封面全空根因之一）；占位改不透明灰底
/// + 音符图标，旧半透明占位在自定义背景上几乎
/// 全透明、看着像封面没加载。
struct SongCoverView: View {
    var song: Song
    var size: CGFloat
    var cornerRadius: CGFloat

    var body: some View {
        AsyncImage(url: song.resolvedCoverURL) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            default:
                ZStack {
                    Color.secondary.opacity(0.35)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.4))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

/// 歌曲行（搜索结果 / 队列共用）。
struct SongRow: View {
    var song: Song
    var isPlaying: Bool
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                SongCoverView(song: song, size: 48, cornerRadius: 8)

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.subheadline)
                        .fontWeight(isPlaying ? .semibold : .regular)
                        .lineLimit(1)
                    Text("\(song.artist)\(song.album.map { " · \($0)" } ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(song.source.displayName)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
                if isPlaying {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // v137：文字随脚下背景明暗变色（按行采样）。
        .adaptiveBackgroundText()
    }
}

/// v31：搜索结果行——与 SongRow 同款版式（封面 + 标题 + 歌手·专辑），
/// 来源标签换成「已收藏」标记：行所在分组已标明平台，不再逐行重复；
/// 在收藏里的歌显示红心 +「已收藏」纯显示（iOS 无收藏切换接口，
/// 不做假按钮，与 FavoriteSongRow 的定版一致）。
struct SearchSongRow: View {
    var song: Song
    var isPlaying: Bool
    var isFavorite: Bool
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                SongCoverView(song: song, size: 48, cornerRadius: 8)

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.subheadline)
                        .fontWeight(isPlaying ? .semibold : .regular)
                        .lineLimit(1)
                    Text("\(song.artist)\(song.album.map { " · \($0)" } ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isFavorite {
                    HStack(spacing: 3) {
                        Image(systemName: "heart.fill")
                        Text("已收藏")
                    }
                    .font(.caption2)
                    .foregroundStyle(.red)
                }
                if isPlaying {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // v137：文字随脚下背景明暗变色（按行采样）。
        .adaptiveBackgroundText()
    }
}

/// v34（ITEM 2）：三列并排用的紧凑行——列宽只有整屏三分之一，
/// 全宽 SearchSongRow（48 封面 + 心形文字）塞不下：小封面 + 标题
/// 两行 + 歌手一行 + 红心小图标。点行播放与已收藏标记与全宽行一致。
struct SearchSongColumnRow: View {
    var song: Song
    var isPlaying: Bool
    var isFavorite: Bool
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 6) {
                SongCoverView(song: song, size: 34, cornerRadius: 6)

                VStack(alignment: .leading, spacing: 1) {
                    Text(song.title)
                        .font(.caption)
                        .fontWeight(isPlaying ? .semibold : .medium)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 3) {
                        Text(song.artist)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                        if isPlaying {
                            Image(systemName: "waveform")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // v137：文字随脚下背景明暗变色（按行采样）。
        .adaptiveBackgroundText()
    }
}

/// v27：首页收藏直列的行——封面 + 标题 + 歌手 · 平台 + 红心。
/// 本列表里每首都是已收藏，红心只作状态显示：iOS 侧没有收藏切换
/// 接口（安卓的心形双向切换在 FavoriteBridge，iOS 未实现），不造假交互。
/// 封面走与 SongRow / 歌单页同一条 AsyncImage 管线（song.coverURL，
/// 由统一解析点 Song(from:source:) 填充）；URL 为 nil 或加载失败时
/// 显示灰占位，与其它列表一致。
struct FavoriteSongRow: View {
    var song: Song
    var isPlaying: Bool
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                SongCoverView(song: song, size: 48, cornerRadius: 8)

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.subheadline)
                        .fontWeight(isPlaying ? .semibold : .regular)
                        .lineLimit(1)
                    Text("\(song.artist) · \(song.sourceLabel ?? song.source.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "heart.fill")
                    .foregroundStyle(.red)
                if isPlaying {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // v137：文字随脚下背景明暗变色（按行采样）。
        .adaptiveBackgroundText()
    }
}

/// v35（ITEM J）：网易云盘页——云盘歌曲列表，点行以云盘列表为
/// 队列从该首播（歌曲是普通网易歌，取址走既有网易正路）。
/// 数据优先用 homeFeed 已拉到的那一份（NeteaseCloudStore，
/// 同一份拉取不重复请求）；没有才自己拉，下拉刷新强拉。
/// 拉不到时页面显示真实原因，不空白装没事。
struct NeteaseCloudView: View {
    @EnvironmentObject private var playback: PlaybackService
    @EnvironmentObject private var sessionStore: SessionStore
    @ObservedObject private var cloudStore = NeteaseCloudStore.shared
    @State private var isLoading = false
    private let api = DefaultMusicSourceAPI()

    var body: some View {
        Group {
            if isLoading && cloudStore.songs.isEmpty {
                ProgressView("加载云盘…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if cloudStore.songs.isEmpty {
                Text(cloudStore.failure ?? "云盘里暂时没有歌曲")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section {
                        Button {
                            Task {
                                await playback.playQueue(
                                    cloudStore.songs, startingAt: 0
                                )
                            }
                        } label: {
                            Label(
                                "播放全部（\(cloudStore.songs.count) 首）",
                                systemImage: "play.fill"
                            )
                        }
                    }
                    ForEach(
                        Array(cloudStore.songs.enumerated()), id: \.offset
                    ) { pair in
                        let song = pair.element
                        Button {
                            Task {
                                await playback.playQueue(
                                    cloudStore.songs, startingAt: pair.offset
                                )
                            }
                        } label: {
                            HStack(spacing: 12) {
                                SongCoverView(song: song, size: 48, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(song.title)
                                        .font(.subheadline)
                                        .fontWeight(
                                            playback.currentSong == song
                                                ? .semibold : .regular
                                        )
                                        .lineLimit(1)
                                    Text(song.artist)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if playback.currentSong == song {
                                    Image(systemName: "waveform")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .themedRowBackground()
                        .adaptiveBackgroundText()
                    }
                    if let failure = cloudStore.failure {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable { await reload() }
            }
        }
        // v138：背景全页面应用——云盘页同背景。
        .background { CustomBackgroundView() }
        .navigationTitle("网易云盘")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 已有 homeFeed 的那一份就直接用，不重复请求。
            if !cloudStore.loaded { await reload() }
        }
    }

    private func reload() async {
        guard let session = sessionStore.session(for: .netease) else {
            cloudStore.replace(
                songs: [], failure: "未登录网易云，请先在设置页登录"
            )
            return
        }
        isLoading = true
        let result = await api.neteaseCloudSongs(session: session)
        cloudStore.replace(songs: result.songs, failure: result.failure)
        isLoading = false
    }
}
