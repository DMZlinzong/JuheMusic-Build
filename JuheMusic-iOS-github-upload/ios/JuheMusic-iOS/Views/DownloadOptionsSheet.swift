import SwiftUI

/// 下载选择弹窗：下载时让用户勾选要下的元素（音频 / 封面 / 歌词，分开选），
/// 默认只勾音频——与安卓手机版 v6 的思路一致。
struct DownloadOptionsSheet: View {
    @EnvironmentObject private var downloadService: DownloadService
    @Environment(\.dismiss) private var dismiss

    var song: Song

    @State private var selection = DownloadSelection.audioOnly
    @State private var quality: AudioQuality = .auto
    @State private var isDownloading = false
    @State private var result: DownloadResult?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(song.title)
                        .font(.headline)
                    Text("\(song.artist) · \(song.source.displayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Section("下载内容") {
                    ForEach(DownloadElement.allCases) { element in
                        Toggle(element.displayName, isOn: binding(for: element))
                    }
                    Text("默认只下音频；勾上封面会多下一个同名图片，勾上歌词会多下一个同名 .lrc。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("音质") {
                    Picker("音质", selection: $quality) {
                        ForEach(AudioQuality.allCases) { quality in
                            Text(quality.displayName).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if isDownloading {
                    Section {
                        ProgressView("下载中…")
                    }
                }

                if let result {
                    Section("已下载") {
                        ForEach(result.files) { file in
                            Text("\(file.element.displayName)：\(file.fileName)")
                                .font(.subheadline)
                        }
                        ForEach(result.failedElements, id: \.element) { failed in
                            Text("\(failed.element.displayName)没下成：\(failed.reason)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始下载") { startDownload() }
                        .disabled(selection.isEmpty || isDownloading)
                }
            }
        }
    }

    private func binding(for element: DownloadElement) -> Binding<Bool> {
        switch element {
        case .audio:
            return Binding(
                get: { selection.audio },
                set: { selection.audio = $0 }
            )
        case .cover:
            return Binding(
                get: { selection.cover },
                set: { selection.cover = $0 }
            )
        case .lyrics:
            return Binding(
                get: { selection.lyrics },
                set: { selection.lyrics = $0 }
            )
        }
    }

    private func startDownload() {
        isDownloading = true
        errorMessage = nil
        result = nil
        Task {
            do {
                let downloadResult = try await downloadService.download(
                    song: song, quality: quality, selection: selection
                )
                await MainActor.run {
                    result = downloadResult
                    isDownloading = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = (error as? SourceError)?.displayMessage
                        ?? error.localizedDescription
                    isDownloading = false
                }
            }
        }
    }
}
