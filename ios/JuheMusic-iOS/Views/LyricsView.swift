import SwiftUI

/// 歌词页：LRC 同步显示，当前行高亮并自动滚动到中间；点任意一行跳到对应位置。
/// 自适应：行高与字号固定，宽度随容器走，iPhone 窄屏与 iPad 宽屏都正常显示。
struct LyricsView: View {
    @EnvironmentObject private var playback: PlaybackService

    private var currentLine: LyricLine? {
        playback.lyrics.line(at: playback.position)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    if playback.lyrics.lines.isEmpty {
                        Text(playback.isLoading ? "歌词加载中…" : "暂无歌词")
                            .foregroundStyle(.secondary)
                            .padding(.top, 60)
                    } else {
                        ForEach(playback.lyrics.lines) { line in
                            let isCurrent = line.id == currentLine?.id
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(isCurrent ? .title3 : .body)
                                .fontWeight(isCurrent ? .semibold : .regular)
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .id(line.id)
                                .onTapGesture {
                                    playback.seek(to: line.time)
                                }
                        }
                    }
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
            }
            .onChange(of: currentLine?.id) { _, newID in
                if let newID {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }
}
