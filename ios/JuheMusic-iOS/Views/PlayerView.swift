import SwiftUI

/// 迷你播放条（贴在 TabView 底部）：封面 + 歌名 + 播放/暂停，点按打开全屏播放器。
struct MiniPlayerBar: View {
    @EnvironmentObject private var playback: PlaybackService
    @Binding var showPlayer: Bool

    var body: some View {
        if let song = playback.currentSong {
            Button { showPlayer = true } label: {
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
            }
            .buttonStyle(.plain)
            // v15：浮成一张液态玻璃卡片（iOS 26+ 玻璃，低版本回退 ultraThinMaterial）。
            .liquidGlass(in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }
}

/// 全屏播放器。自适应布局：
/// - 窄屏（iPhone）：纵向滚动——封面、标题、进度条、控制按钮、歌词依次往下；
/// - 宽屏（iPad）：左右两栏——左栏封面与控制，右栏歌词；横竖屏、分屏都适用，
///   歌词区最小宽度 280pt，窄到放不下时自动退回纵向布局。
struct PlayerView: View {
    @EnvironmentObject private var playback: PlaybackService
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var showQueue = false
    @State private var showDownloadOptions = false

    var body: some View {
        NavigationStack {
            Group {
                if horizontalSizeClass == .regular {
                    HStack(alignment: .top, spacing: 0) {
                        playerColumn
                            .frame(maxWidth: 420)
                            .padding()
                        Divider()
                        LyricsView()
                            .frame(minWidth: 280, maxWidth: .infinity)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            playerColumn
                                .padding()
                            Divider()
                            LyricsView()
                                .padding(.horizontal)
                        }
                    }
                }
            }
            .navigationTitle("正在播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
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
    }

    private var playerColumn: some View {
        VStack(spacing: 20) {
            AsyncImage(url: playback.currentSong?.coverURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    Color.secondary.opacity(0.2)
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 280, height: 280)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(radius: 8)

            VStack(spacing: 4) {
                Text(playback.currentSong?.title ?? "未在播放")
                    .font(.title3)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Text(playback.currentSong?.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            VStack(spacing: 4) {
                Slider(
                    value: Binding(
                        get: { playback.position },
                        set: { playback.seek(to: $0) }
                    ),
                    in: 0...(playback.duration > 0 ? playback.duration : 1)
                )
                HStack {
                    Text(formatTime(playback.position))
                    Spacer()
                    Text(formatTime(playback.duration))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 40) {
                Button { Task { await playback.previous() } } label: {
                    Image(systemName: "backward.fill").font(.title2)
                }
                Button { playback.togglePlayPause() } label: {
                    Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                }
                Button { Task { await playback.next() } } label: {
                    Image(systemName: "forward.fill").font(.title2)
                }
            }
            .buttonStyle(.plain)

            HStack(spacing: 24) {
                Button { showQueue = true } label: {
                    Label("播放队列", systemImage: "list.bullet")
                }
                Button { showDownloadOptions = true } label: {
                    Label("下载", systemImage: "arrow.down.circle")
                }
                .disabled(playback.currentSong == nil)
            }
            .font(.subheadline)
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
