import SwiftUI

/// 播放队列页：当前播放的歌高亮，点任意一行切到那首。
struct QueueView: View {
    @EnvironmentObject private var playback: PlaybackService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if playback.queue.isEmpty {
                    Text("播放队列是空的")
                        .foregroundStyle(.secondary)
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
                    }
                }
            }
            .navigationTitle("播放队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
