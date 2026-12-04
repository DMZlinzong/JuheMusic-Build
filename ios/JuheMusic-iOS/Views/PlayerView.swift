import SwiftUI

/// 迷你播放条（贴在 TabView 底部）：封面 + 歌名 + 模式 / 上一曲 /
/// 播放暂停 / 下一曲控制组，点按空白处打开全屏播放器。
struct MiniPlayerBar: View {
    @EnvironmentObject private var playback: PlaybackService
    @Binding var showPlayer: Bool

    var body: some View {
        if let song = playback.currentSong {
            // v16：外层 Button 包内层播放/暂停 Button 是 SwiftUI 未定义结构
            //（内层不一定响应），改成整行 onTapGesture 开播放器 + 内层独立 Button。
            HStack(spacing: 10) {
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
                // v114：播放模式切换（顺序/随机）——与播放
                // 页控制行同源同状态（PlaybackService.
                // playMode），图标随当前模式：顺序 arrow.
                // right、随机 shuffle。
                // v115：控制组补齐上一曲 / 下一曲（用户要求
                // 卡片也要三键）——四钮同排，各 32pt 热区；
                // 上一曲/下一曲与播放页 transportRow 同口
                // 径（Task { await previous()/next() }，
                // next 经 v114 共用 playMode 选歌）。
                HStack(spacing: 2) {
                    Button {
                        playback.togglePlayMode()
                    } label: {
                        Image(systemName: playback.playMode == .shuffle
                              ? "shuffle" : "arrow.right")
                            .font(.body)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button {
                        Task { await playback.previous() }
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.body)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button {
                        playback.togglePlayPause()
                    } label: {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button {
                        Task { await playback.next() }
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.body)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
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
/// 下一曲 / 队列 / 播放模式）。底部播放诊断小字 v22 新增、v114 正式版
/// 已删渲染（内部仍发布、供失败文案取用）。
/// 与参考图的差异（数据/功能不存在，不造假、不放假按钮）：
/// - 演职员（作词/作曲/编曲…）：Song 模型没有这些数据，整块省略；
/// - 评论/分享：无此功能，省略；
/// - 播放模式只有顺序/随机两态（v114 新增，见控制行与底部卡片），
///   单曲循环/列表循环无此状态，省略。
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
    @State private var pendingQishuiFavorites: Set<String> = []
    /// v35（ITEM C）：自绘进度条的拖动中位置（nil = 未拖动）。
    @State private var scrubPosition: TimeInterval?
    private let favoriteAPI = DefaultMusicSourceAPI()

    var body: some View {
        // v35（ITEM C）定因保留：背景封面图（resizable+scaledToFill
        // 且无定框）会以图片自身像素尺寸（实测约 786pt = 2×视口）
        // 撑大容器、带歪一切按容器量宽的布局——故背景必须显式定框
        // + clipped，图片再大也撑不动任何东西。
        // v37（ITEM Q1）：改标准安全区结构。v36 把 ignoresSafeArea
        // 加在根层 GeometryReader 本体上，背景是满屏了，但 reader
        // 撑满全屏后自报 safeAreaInsets 恒为 0，前景按它手算补的
        // 边距等于没补（顶 +6 / 底 +14），标题/顶栏顶进状态栏与
        // 灵动岛（15:41 真机截图）。现只有背景层 ignoresSafeArea
        // 出血满屏，前景回正常布局流，系统安全区自动生效，不再
        // 手算任何 inset；宽屏 720 限宽改由前景 maxWidth 承担。
        ZStack {
            GeometryReader { geo in
                backgroundView
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
            .ignoresSafeArea()
            VStack(spacing: 0) {
                header
                // v32（BUG 1）：取址/加载失败的显著提示 — 标题正下方
                // 橙字 + 图标整行展示。Text 保持弹性宽在列内换行。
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
                    if playback.currentSong?.source == .qishui,
                       let url = URL(string: "https://music.douyin.com/") {
                        Link("打开汽水音乐官网", destination: url)
                            .font(.footnote)
                    }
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
                // v65（任务一）：后台对账失败提示（如 QQ 待定
                // 删除超时回滚）——没有在等的调用，失败经共享
                // 收藏态暂存，在本页同一个提示位展示。
                if favoriteNotice == nil,
                   let failureNotice = favorites.failureNotice {
                    Text(failureNotice)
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
                // v114（正式版清理）：原底部播放诊断小字
                // 行已删（PlaybackService.lastDiagnostic
                // 内部照常发布、仍供失败文案取用，UI 不再
                // 渲染，见 V114-NOTES）。
            }
            .padding(.horizontal, 22)
            .padding(.top, 6)
            .padding(.bottom, 14)
            .frame(maxWidth: horizontalSizeClass == .regular ? 720 : .infinity)
        }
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
                    .disabled(song.source == .qishui
                              && pendingQishuiFavorites.contains(song.id))
                    .accessibilityLabel(isFavorite ? "取消收藏" : "收藏")
                }
            }
        }
    }

    /// v35（ITEM I）：收藏切换——乐观翻转共享收藏态（爱心立刻
    /// 变色、首页红心标记同步），真写接口在后台跑；失败把状态
    /// 翻回去并显示服务端原因，绝不只改本地装成功。
    private func toggleFavorite(_ song: Song) {
        let isQishui = song.source == .qishui
        if isQishui {
            guard pendingQishuiFavorites.insert(song.id).inserted else { return }
        }
        let existing = favorites.matchingFavorite(for: song)
        let target = existing == nil
        let writeSong = isQishui ? (existing ?? song) : song
        favorites.set(writeSong, collected: target)
        favoriteNotice = nil
        favorites.clearFailureNotice()
        Task {
            defer {
                if isQishui { pendingQishuiFavorites.remove(song.id) }
            }
            do {
                try await favoriteAPI.setFavorite(song: writeSong, collected: target)
                if isQishui, !target {
                    favorites.set(writeSong, collected: false)
                }
            } catch {
                favorites.set(writeSong, collected: !target)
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
            Spacer()
            // v114：播放模式切换（顺序/随机）——与底部
            // 播放卡片同源同状态（PlaybackService.
            // playMode / togglePlayMode）。
            Button { playback.togglePlayMode() } label: {
                Image(systemName: playback.playMode == .shuffle
                      ? "shuffle" : "arrow.right")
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
