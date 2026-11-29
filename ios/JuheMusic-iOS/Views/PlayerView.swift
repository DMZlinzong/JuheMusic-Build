import SwiftUI

/// 迷你播放条（贴在 TabView 底部）：封面 + 歌名 + 播放/暂停，点按打开全屏播放器。
struct MiniPlayerBar: View {
    @EnvironmentObject private var playback: PlaybackService
    @Binding var showPlayer: Bool

    var body: some View {
        if let song = playback.currentSong {
            // v16：外层 Button 包内层播放/暂停 Button 是 SwiftUI 未定义结构
            //（内层不一定响应），改成整行 onTapGesture 开播放器 + 内层独立 Button。
            HStack(spacing: 12) {
                AsyncImage(url: song.coverURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        Color.secondary.opacity(0.2)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.subheadline)
                        .lineLimit(1)
                    Text(song.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    playback.togglePlayPause()
                } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture { showPlayer = true }
            // v15：浮成一张液态玻璃卡片（iOS 26+ 玻璃，低版本回退 ultraThinMaterial）。
            .liquidGlass(in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }
}

/// 全屏播放器（v22 按网易云官方播放页改版）：
/// 封面虚化染色背景 + 居中歌名/歌手头 + 同步歌词（当前行高亮、自动滚动）+
/// 进度条（已播 / 音质标签 / 总时长）+ 控制行（下载 / 上一曲 / 播放暂停 /
/// 下一曲 / 队列）。底部一行小字是最近一次播放尝试的诊断（v22 新增，
/// 播不了时截图这一行即可定位）。
/// 与参考图的差异（数据/功能不存在，不造假、不放假按钮）：
/// - 演职员（作词/作曲/编曲…）：Song 模型没有这些数据，整块省略；
/// - 评论/分享：无此功能，省略；
/// - 播放模式（循环/随机）：PlaybackService 没有模式状态，省略。
/// v35（ITEM I）：爱心已接三平台真收藏写接口（见 header 的爱心钮）。
/// 宽屏（iPad）内容居中限宽 720pt，背景铺满。
struct PlayerView: View {
    @EnvironmentObject private var playback: PlaybackService
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var showQueue = false
    @State private var showDownloadOptions = false
    /// v35（ITEM I）：共享收藏态（首页灌入、爱心乐观翻转、失败回滚）。
    @ObservedObject private var favorites = FavoritesState.shared
    /// v35（ITEM I）：收藏写失败的就地提示（标题下橙字，与播放错误同款）。
    @State private var favoriteNotice: String?
    /// v35（ITEM C）：自绘进度条的拖动中位置（nil = 未拖动）。
    @State private var scrubPosition: TimeInterval?
    private let favoriteAPI = DefaultMusicSourceAPI()

    var body: some View {
        // v35（ITEM C，第三轮定因）：GeometryReader 提到最外层——它
        // 量到的是 fullScreenCover 给的真实视口，而不是任何子视图
        // 的尺寸。v34 把 GeometryReader 放在 ZStack 里、背景封面图
        // （resizable+scaledToFill 且无定框）以图片自身像素尺寸
        // （实测约 786pt = 2×视口 393）把 ZStack 撑大，GeometryReader
        // 忠实量到 786、硬列宽跟着错：控制行实测宽 742pt 居中溢出
        // （上一曲中心距屏左仅 12pt、下载/队列钮飞出屏外、滑块轨道
        // 同宽）。现背景在本层按 geo 尺寸显式定框 + clipped，图片
        // 再大也撑不动任何东西；列宽 = min(视口, 宽屏 720)。
        GeometryReader { geo in
            let columnWidth = min(
                geo.size.width,
                horizontalSizeClass == .regular ? 720 : geo.size.width
            )
            ZStack {
                backgroundView
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                VStack(spacing: 0) {
                    header
                    // v32（BUG 1）：取址/加载失败的显著提示 — 标题正下方
                    // 橙字 + 图标整行展示。v35：去掉 v34 的显式硬宽
                    // frame（列宽已由根层量准），Text 保持弹性宽在
                    // 列内换行。
                    if let playbackError = playback.playbackError {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(playbackError)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                    }
                    // v35（ITEM I）：收藏写失败提示（乐观翻转已回滚）。
                    if let favoriteNotice {
                        Text(favoriteNotice)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    }
                    LyricsView(onDarkBackground: true)
                        .frame(maxHeight: .infinity)
                    progressSection
                        .padding(.top, 10)
                    transportRow
                        .padding(.top, 14)
                    if let diagnostic = playback.lastDiagnostic {
                        Text(diagnostic)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 22)
                // v36（ITEM P1）：根层已 ignoresSafeArea、geo 是真
                // 全屏尺寸——前景内容改按 geo.safeAreaInsets 补回
                // 安全区内边距（上 = 状态栏高 + 6，下 = 小横条
                // 高 + 14），布局位置与 v35 一致，只是不再露白。
                .padding(.top, geo.safeAreaInsets.top + 6)
                .padding(.bottom, geo.safeAreaInsets.bottom + 14)
                .frame(width: columnWidth)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        // v36（ITEM P1）：播放页上下白边定因——GeometryReader 此前
        // 量到的是安全区内矩形（fullScreenCover 里上下各被让出一
        // 截），背景封面按该矩形定框铺，矩形外露出 cover 底层白
        // 色。根层 ignoresSafeArea 后 geo = 真全屏，背景铺满整屏；
        // 前景仍靠 safeAreaInsets 补回内边距留在安全区内（见上）。
        .ignoresSafeArea()
        .sheet(isPresented: $showQueue) {
            QueueView()
        }
        .sheet(isPresented: $showDownloadOptions) {
            if let song = playback.currentSong {
                DownloadOptionsSheet(song: song)
            }
        }
    }

    /// 封面虚化染色背景：封面图放大虚化 + 暖暗打底 + 黑色渐变压暗，
    /// 无封面时退到暖灰棕纯色（与参考图的整体色调一致）。
    /// v35：尺寸由调用方按视口定框并 clipped，本视图不再自报尺寸。
    private var backgroundView: some View {
        ZStack {
            Color(red: 0.23, green: 0.19, blue: 0.17)
            if let coverURL = playback.currentSong?.coverURL {
                AsyncImage(url: coverURL) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFill()
                            .scaleEffect(1.25)
                            .blur(radius: 55)
                            .saturation(1.2)
                    }
                }
            }
            LinearGradient(
                colors: [Color.black.opacity(0.28), Color.black.opacity(0.52)],
                startPoint: .top, endPoint: .bottom
            )
        }
    }

    /// 居中歌名/歌手 + 左上角下拉关闭（参考图同款布局）。
    private var header: some View {
        ZStack {
            VStack(spacing: 3) {
                Text(playback.currentSong?.title ?? "未在播放")
                    .font(.headline)
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(playback.currentSong?.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            .padding(.horizontal, 52)
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                Spacer()
                // v35（ITEM I）：爱心——点击立刻翻转（乐观），后台
                // 真调该平台收藏写接口，失败回滚并在标题下提示。
                if let song = playback.currentSong {
                    let isFavorite = favorites.contains(song)
                    Button { toggleFavorite(song) } label: {
                        Image(systemName: isFavorite ? "heart.fill" : "heart")
                            .font(.title3)
                            .foregroundStyle(isFavorite ? Color.red : .white)
                            .frame(width: 38, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isFavorite ? "取消收藏" : "收藏")
                }
            }
        }
    }

    /// v35（ITEM I）：收藏切换——乐观翻转共享收藏态（爱心立刻
    /// 变色、首页红心标记同步），真写接口在后台跑；失败把状态
    /// 翻回去并显示服务端原因，绝不只改本地装成功。
    private func toggleFavorite(_ song: Song) {
        let target = !favorites.contains(song)
        favorites.set(song, collected: target)
        favoriteNotice = nil
        Task {
            do {
                try await favoriteAPI.setFavorite(song: song, collected: target)
            } catch {
                favorites.set(song, collected: !target)
                favoriteNotice = (error as? SourceError)?.displayMessage
                    ?? error.localizedDescription
            }
        }
    }

    /// 进度条：已播时间 / 居中音质标签（命中才显示）/ 总时长。
    /// v35（ITEM C）：系统 Slider 换自绘——轨道 4pt + 滑块 14pt
    /// 白圆点（带阴影），尺寸由代码定死，不再受系统 Slider 在
    /// 异常列宽下把填充段+滑块渲染成大椭圆的影响；拖动中显示
    /// 拖动位置，松手才 seek（与旧 Slider 的连续 seek 不同，
    /// 避免拖动中反复打断取流）。
    private var progressSection: some View {
        let effectiveDuration = playback.duration > 0 ? playback.duration : 1
        let displayedPosition = scrubPosition ?? playback.position
        return VStack(spacing: 5) {
            GeometryReader { barGeo in
                let width = max(barGeo.size.width, 1)
                let fraction = min(
                    max(displayedPosition / effectiveDuration, 0), 1
                )
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.25))
                        .frame(height: 4)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: width * fraction, height: 4)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                        .shadow(radius: 2)
                        .offset(x: width * fraction - 7)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let f = min(max(value.location.x / width, 0), 1)
                            scrubPosition = f * effectiveDuration
                        }
                        .onEnded { value in
                            let f = min(max(value.location.x / width, 0), 1)
                            playback.seek(to: f * effectiveDuration)
                            scrubPosition = nil
                        }
                )
            }
            .frame(height: 24)
            HStack {
                Text(formatTime(displayedPosition))
                Spacer()
                if let quality = playback.currentQualityText {
                    Text(quality)
                }
                Spacer()
                Text(formatTime(playback.duration))
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.6))
        }
    }

    /// 控制行：下载 / 上一曲 / 大播放暂停 / 下一曲 / 队列（全部有真实功能）。
    private var transportRow: some View {
        HStack {
            Button { showDownloadOptions = true } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.title2)
            }
            .disabled(playback.currentSong == nil)
            Spacer()
            Button { Task { await playback.previous() } } label: {
                Image(systemName: "backward.fill")
                    .font(.title)
            }
            Spacer()
            Button { playback.togglePlayPause() } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 52))
            }
            Spacer()
            Button { Task { await playback.next() } } label: {
                Image(systemName: "forward.fill")
                    .font(.title)
            }
            Spacer()
            Button { showQueue = true } label: {
                Image(systemName: "music.note.list")
                    .font(.title2)
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
