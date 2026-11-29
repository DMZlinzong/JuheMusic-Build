import SwiftUI

/// 歌词页：LRC 同步显示，当前行高亮并自动滚动到中间；点任意一行跳到对应位置。
/// 自适应：行高与字号固定，宽度随容器走，iPhone 窄屏与 iPad 宽屏都正常显示。
/// v31：栈由 LazyVStack 改普通 VStack + 行 Text 加 fixedSize 强制换行——
/// 懒惰栈按子视图理想尺寸定宽，长歌词行以单行理想宽度（500pt+）把播放页
/// 整个内容列撑宽过屏幕（用户 2026-11-29 12:15 截图：歌词两头被切、控制
/// 行两端按钮被推出半个）。歌词行数至多数百行，全量排版开销可接受。
struct LyricsView: View {
    /// v22：播放页是封面虚化的深色背景，歌词改白字左对齐大字号（网易云样式）；
    /// 默认 false 时保持原有居中样式。
    var onDarkBackground: Bool = false
    @EnvironmentObject private var playback: PlaybackService

    private var currentLine: LyricLine? {
        playback.lyrics.line(at: playback.position)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: onDarkBackground ? 20 : 16) {
                    if playback.lyrics.lines.isEmpty {
                        Text(playback.isLoading ? "歌词加载中…" : "暂无歌词")
                            .foregroundStyle(onDarkBackground ? .white.opacity(0.55) : .secondary)
                            // v34：与歌词行同规矩——弹性宽 + 换行，不许撑宽。
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else {
                        ForEach(playback.lyrics.lines) { line in
                            let isCurrent = line.id == currentLine?.id
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(isCurrent
                                    ? (onDarkBackground ? .title2 : .title3)
                                    : (onDarkBackground ? .title3 : .body))
                                .fontWeight(isCurrent ? .semibold : .regular)
                                .foregroundStyle(isCurrent
                                    ? (onDarkBackground ? .white : .primary)
                                    : (onDarkBackground ? .white.opacity(0.5) : .secondary))
                                .multilineTextAlignment(onDarkBackground ? .leading : .center)
                                // v31：fixedSize 强制按提议宽度换行，不按单行
                                // 理想宽度撑宽容器（见文件头定因）。
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(
                                    maxWidth: .infinity,
                                    alignment: onDarkBackground ? .leading : .center
                                )
                                .id(line.id)
                                .onTapGesture {
                                    playback.seek(to: line.time)
                                }
                        }
                    }
                }
                // v34：内栈宽度显式封顶为滚动区提议宽度（与 PlayerView
                // 内容列同规矩：宽度由容器给定，不由最长歌词行决定）。
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
            }
            // v31：滚动区宽度显式收进容器提议宽度，不随内容理想宽度外扩。
            .frame(maxWidth: .infinity)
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
