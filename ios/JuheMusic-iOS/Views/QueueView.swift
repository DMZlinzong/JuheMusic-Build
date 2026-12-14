import SwiftUI

/// 播放队列页：当前播放的歌高亮，点任意一行切到那首。
/// v28：「定位正在播放」按钮——滚动到当前曲并短暂高亮该行
/// （队列里当前曲必然存在，无需未找到提示）。
struct QueueView: View {
    @EnvironmentObject private var playback: PlaybackService
    @Environment(\.dismiss) private var dismiss
    @State private var highlightedIndex: Int?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if playback.queue.isEmpty {
                        Text("播放队列是空的")
                            .foregroundStyle(.secondary)
                            .themedRowBackground()
                            .adaptiveBackgroundText()
                    } else {
                        ForEach(Array(playback.queue.enumerated()), id: \.element.id) { item in
                            let index = item.offset
                            let song = item.element
                            let isCurrent = index == playback.currentIndex
                            Button {
                                Task {
                                    await playback.playQueue(playback.queue, startingAt: index)
                                }
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(song.title)
                                            .fontWeight(isCurrent ? .semibold : .regular)
                                            .lineLimit(1)
                                        Text(song.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "waveform")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .id(index)
                            .listRowBackground(
                                highlightedIndex == index
                                    ? Color.accentColor.opacity(0.22)
                                    : Color.secondary.opacity(0.12)
                            )
                            .adaptiveBackgroundText()
                        }
                    }
                }
                .navigationTitle("播放队列")
                // v138：背景全页面应用——队列浮窗同背景。
                .scrollContentBackground(.hidden)
                .background { CustomBackgroundView() }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            locateCurrent(proxy: proxy)
                        } label: {
                            Label("定位正在播放", systemImage: "scope")
                        }
                        .disabled(playback.queue.isEmpty)
                    }
                }
            }
        }
    }

    private func locateCurrent(proxy: ScrollViewProxy) {
        let index = playback.currentIndex
        guard playback.queue.indices.contains(index) else { return }
        withAnimation {
            proxy.scrollTo(index, anchor: .center)
        }
        highlightedIndex = index
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if highlightedIndex == index { highlightedIndex = nil }
        }
    }
}
