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
/// - 爱心/评论/分享：iOS 侧没有收藏写接口与评论功能，省略；
/// - 播放模式（循环/随机）：PlaybackService 没有模式状态，省略。
/// 宽屏（iPad）内容居中限宽 720pt，背景铺满。
struct PlayerView: View {
    @EnvironmentObject private var playback: PlaybackService
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var showQueue = false
    @State private var showDownloadOptions = false

    var body: some View {
        ZStack {
            backgroundView
            // v34（ITEM 5，系统性修）：内容列宽度改由 GeometryReader
            // 给定硬宽度（视口宽，宽屏封顶 720），不再由子视图理想
            // 宽度决定。v31 的歌词行、v32 的标题下错误行先后复发同一
            // 机制：某个长 Text 的单行理想宽度（数百 pt）经 HStack/VStack
            // 理想宽度求和把整列撑过屏幕、居中后左右对称溢出（错误文案
            // 左端被切、控制行两端按钮各悬出半个）。给定硬宽度后，
            // 任何子视图只能在列宽内换行/截断，不许再参与撑宽。
            GeometryReader { geo in
                let columnWidth = min(
                    geo.size.width,
                    horizontalSizeClass == .regular ? 720 : .infinity
                )
                VStack(spacing: 0) {
                    header
                    // v32（BUG 1）：取址/加载失败的显著提示 — 标题正下方
                    // 橙字 + 图标整行展示，不再只有底部诊断小字（录像里
                    // 失败原因埋在最底部，用户根本看不见）。成功播放时
                    // playbackError 为 nil，本行不存在，版式与 v31 一致。
                    // v34：错误 Text 给 frame(maxWidth:.infinity) 成为
                    // HStack 内的弹性项——按剩余宽度换行，不按理想宽度
                    // 撑宽（只加 fixedSize 不够，见文件头定因）。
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
                        .frame(width: columnWidth - 44, alignment: .leading)
                        .padding(.top, 10)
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
                            // v31：诊断含长地址/长串，强制在列宽内换行，
                            // 不许按理想宽度把内容列撑出屏幕（见 LyricsView 定因）。
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 6)
                .padding(.bottom, 14)
                .frame(width: columnWidth)
                .frame(maxWidth: .infinity, alignment: .center)
            }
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
        .ignoresSafeArea()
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
            }
        }
    }

    /// 进度条：已播时间 / 居中音质标签（命中才显示）/ 总时长。
    private var progressSection: some View {
        VStack(spacing: 5) {
            Slider(
                value: Binding(
                    get: { playback.position },
                    set: { playback.seek(to: $0) }
                ),
                in: 0...(playback.duration > 0 ? playback.duration : 1)
            )
            .tint(.white)
            HStack {
                Text(formatTime(playback.position))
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
