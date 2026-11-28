import SwiftUI

/// 首页：搜索 + 推荐。自适应布局（iPhone 窄屏 / iPad 宽屏通用）：
/// - 窄屏（compact）：单列；推荐按钮用 AdaptiveRecommendationRow，
///   放不下时自动退成横向滚动，按钮永远可点——安卓折叠屏小屏上
///   “推荐按钮看不见”的问题，在 iOS 侧用这种方式避免；
/// - 宽屏（regular，iPad / 分屏大宽度）：推荐用自适应列数的网格，
///   内容居中、最大宽度限制在 720pt，保证横竖屏都好看。
struct HomeView: View {
    @EnvironmentObject private var playback: PlaybackService
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var viewModel = HomeViewModel()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedRecommendationSong: Song?
    /// v17：搜索框聚焦状态——聚焦中（或有关键词）时在搜索框右侧显示“取消”。
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("聚合音乐")
                .onChange(of: viewModel.keyword) { _, _ in
                    viewModel.searchKeywordChanged()
                }
                .onChange(of: viewModel.selectedSource) { _, _ in
                    viewModel.sourceChanged()
                }
                // v21：登录态变化（登录成功/退出）后自动重拉推荐——v20 之前
                // 只在首页出现与切音源时拉一次，在设置页登录完回到首页，
                // 每日推荐/我喜欢永远不刷新。
                .onChange(of: sessionStore.sessions) { _, _ in
                    Task { await viewModel.loadRecommendations() }
                }
                .task {
                    await viewModel.loadRecommendations()
                }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // v16：搜索框改回顶部——系统 .searchable 在 iOS 26/27 的悬浮导航 UI
                // 里会把搜索框渲染到底部（播放条上方），与用户要的布局相反。自定义
                // TextField 放在 VStack 第一个，位置由顺序定死：标题 → 搜索框 →
                // 音源切换 → 推荐/搜索结果；底部只留播放条 + 导航栏。
                searchField
                sourcePicker
                if !viewModel.keyword.trimmingCharacters(in: .whitespaces).isEmpty {
                    searchResultsSection
                } else {
                    recommendationsSection
                }
            }
            .padding()
            .frame(maxWidth: horizontalSizeClass == .regular ? 720 : .infinity)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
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
    }

    private var sourcePicker: some View {
        Picker("音源", selection: $viewModel.selectedSource) {
            ForEach(MusicSource.allCases) { source in
                Text(source.displayName).tag(source)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("音源选择")
    }

    // MARK: - 搜索结果

    private var searchResultsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if viewModel.isSearching {
                ProgressView("搜索中…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 40)
            } else if let message = viewModel.errorMessage, viewModel.searchResults.isEmpty {
                Text(message)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 40)
            } else {
                ForEach(viewModel.searchResults) { song in
                    SongRow(song: song, isPlaying: playback.currentSong == song) {
                        Task { await viewModel.playResult(song, playback: playback) }
                    }
                }
            }
        }
    }

    // MARK: - 推荐

    private var recommendationsSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            if viewModel.recommendationsService.isLoading
                && viewModel.recommendationsService.sections.isEmpty {
                ProgressView("加载推荐…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 40)
            }
            ForEach(viewModel.recommendationsService.sections) { section in
                VStack(alignment: .leading, spacing: 12) {
                    Text(section.title)
                        .font(.headline)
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
                }
            }
            // v21 诊断：QQ 每日推荐/我喜欢的逐项成败（含服务端 code）小字显示，
            // 失败时截图这一行就能定位，不再静默兜底。
            if let diagnostic = viewModel.recommendationsService.lastDiagnostic {
                Text(diagnostic)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func handleRecommendationTap(
        _ item: RecommendationItem, in section: RecommendationSection
    ) {
        if let song = item.song {
            // v21：整区入队从点中的这首开始（每日推荐/我喜欢是歌单，
            // 只播一首就停不对）；单首区退回原行为。
            let songs = section.items.compactMap { $0.song }
            if songs.count > 1, let index = songs.firstIndex(of: song) {
                Task { await playback.playQueue(songs, startingAt: index) }
            } else {
                Task { await playback.playQueue([song], startingAt: 0) }
            }
        } else if let keyword = item.keyword {
            viewModel.keyword = keyword
            viewModel.searchKeywordChanged()
        }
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

/// 推荐小芯片（窄屏横向行用）。
struct RecommendationChip: View {
    var item: RecommendationItem
    var onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            Text(item.title)
                .font(.subheadline)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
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
                AsyncImage(url: song.coverURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        Color.secondary.opacity(0.2)
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 8))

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
    }
}
