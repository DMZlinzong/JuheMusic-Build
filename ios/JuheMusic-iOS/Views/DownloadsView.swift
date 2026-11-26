import SwiftUI

/// 下载页：已下载到本地的文件列表。
/// 保存位置：应用沙盒 Documents/JuheMusic（对标安卓 Download/JuheMusic），
/// 可在 iPhone/iPad 的“文件”App → 我的 iPhone → 聚合音乐 → JuheMusic 里看到。
struct DownloadsView: View {
    @EnvironmentObject private var downloadService: DownloadService
    @State private var files: [DownloadedFile] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("下载保存在“文件”App → 聚合音乐 → JuheMusic 文件夹中，音频、封面、歌词与音频同名。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("已下载") {
                    if files.isEmpty {
                        Text("还没有下载的文件")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(files) { file in
                            HStack {
                                Image(systemName: icon(for: file.element))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.fileName)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text("\(file.element.displayName) · \(formatSize(file.sizeBytes))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle("下载")
            .task { reload() }
            .onAppear { reload() }
        }
    }

    private func reload() {
        files = downloadService.downloadedFiles()
    }

    private func icon(for element: DownloadElement) -> String {
        switch element {
        case .audio: return "music.note"
        case .cover: return "photo"
        case .lyrics: return "text.quote"
        }
    }

    private func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }
}
