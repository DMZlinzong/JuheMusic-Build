import SwiftUI

/// 下载页：已下载到本地的文件列表。
/// 保存位置：应用沙盒 Documents/JuheMusic（对标安卓 Download/JuheMusic），
/// 可在 iPhone/iPad 的“文件”App → 我的 iPhone → 聚合音乐 → JuheMusic 里看到。
/// v38（ITEM R1）：根容器三页常驻 ZStack 靠 opacity 切页，本页的
/// .task/.onAppear 只在进程启动时跑一次——此前切到本页从不刷新，
/// 列表恒停在启动瞬间的快照（通常为空）。现由 ContentView 把
/// isActive 传入，切到本页即 reload；下载状态变化也 reload，
/// 刚下完切过来/停在本页都能立刻看到。音频行显示登记表里的
/// 标题/歌手（旧文件按文件名回解），点击可播。
/// v41：每行加删除按钮（按文件名基名删整首：音频+同名封面/歌词+
/// 登记），右上角「全部删除」带二次确认；删的正是当前播放歌曲时
/// 先经 PlaybackService.handleDeletedDownload 顺延/停播，再删文件。
struct DownloadsView: View {
    @EnvironmentObject private var downloadService: DownloadService
    @EnvironmentObject private var playback: PlaybackService
    @State private var files: [DownloadedFile] = []
    @State private var showDeleteAllConfirm = false

    /// 本页是否为当前选中页（根容器 opacity 切页的激活信号）。
    var isActive: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("下载保存在“文件”App → 聚合音乐 → JuheMusic 文件夹中，音频、封面、歌词与音频同名。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .themedRowBackground()
                        .adaptiveBackgroundText()
                }
                Section("已下载") {
                    if files.isEmpty {
                        Text("还没有下载的文件")
                            .foregroundStyle(.secondary)
                            .themedRowBackground()
                            .adaptiveBackgroundText()
                    } else {
                        ForEach(files) { file in
                            row(for: file)
                                .themedRowBackground()
                                .adaptiveBackgroundText()
                        }
                    }
                }
            }
            .navigationTitle("下载")
            // v138：背景全页面应用——下载页同背景，
            // List 底隐藏、行底半透明、文字变色。
            .scrollContentBackground(.hidden)
            .background { CustomBackgroundView() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        showDeleteAllConfirm = true
                    } label: {
                        Label("全部删除", systemImage: "trash")
                    }
                    .disabled(files.isEmpty)
                }
            }
            .confirmationDialog(
                "删除全部下载？", isPresented: $showDeleteAllConfirm,
                titleVisibility: .visible
            ) {
                Button("全部删除", role: .destructive) { deleteAll() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除全部已下载的音频、封面与歌词文件，此操作不可恢复。")
            }
            .task { reload() }
            .onAppear { reload() }
            .onChange(of: isActive) { active in
                if active { reload() }
            }
            .onChange(of: downloadService.states) { _ in
                reload()
            }
        }
    }

    @ViewBuilder
    private func row(for file: DownloadedFile) -> some View {
        let baseName = file.url.deletingPathExtension().lastPathComponent
        if file.element == .audio, let song = displaySong(for: file) {
            HStack {
                Button {
                    Task { await playback.playQueue([song], startingAt: 0) }
                } label: {
                    HStack {
                        Image(systemName: icon(for: file.element))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text("\(song.artist) · \(file.element.displayName) · \(formatSize(file.sizeBytes))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "play.circle")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                deleteButton(baseName: baseName)
            }
        } else {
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
                deleteButton(baseName: baseName)
            }
        }
    }

    /// 逐首删除按钮（v41）：按基名删整首歌的全部本地文件。
    private func deleteButton(baseName: String) -> some View {
        Button(role: .destructive) {
            deleteSong(baseName: baseName)
        } label: {
            Image(systemName: "trash")
                .foregroundStyle(.red)
                .padding(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    /// 删一首：先让播放侧处理「删的正是当前歌曲」（顺延/停播），
    /// 再删文件，最后 reload 让该行立即消失。
    private func deleteSong(baseName: String) {
        Task {
            await playback.handleDeletedDownload(baseName: baseName)
            downloadService.deleteDownload(baseName: baseName)
            reload()
        }
    }

    /// 全部删除：当前歌曲若在已下载集合里，同样先走播放侧处理。
    private func deleteAll() {
        let baseNames = Set(files.map {
            $0.url.deletingPathExtension().lastPathComponent
        })
        Task {
            if let current = playback.currentSong,
               baseNames.contains(current.safeFileBaseName) {
                await playback.handleDeletedDownload(
                    baseName: current.safeFileBaseName
                )
            }
            downloadService.deleteAllDownloads()
            reload()
        }
    }

    /// 音频行展示/播放用的 Song：优先下载登记表（真 id/来源，
    /// 播放时解析链先命中下载同步的播放缓存、再网络、最后离线
    /// 同名文件回退）；旧文件无登记时按文件名「歌手 - 歌名」回解
    /// （按第一个 " - " 切分，拼回 safeFileBaseName 恒等往返，
    /// 离线回退按基名扫目录必中），来源无从得知时按网易构造，
    /// 其网络解析会快速失败、最终落到离线文件。
    private func displaySong(for file: DownloadedFile) -> Song? {
        let baseName = file.url.deletingPathExtension().lastPathComponent
        if let registered = DownloadService.registeredSong(forFileBaseName: baseName) {
            return registered
        }
        let parts = baseName.components(separatedBy: " - ")
        guard parts.count >= 2 else { return nil }
        let artist = parts[0].trimmingCharacters(in: .whitespaces)
        let title = parts.dropFirst().joined(separator: " - ")
            .trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return Song(
            id: "local-file-\(baseName)", title: title, artist: artist,
            album: nil, source: .netease, duration: 0, coverURL: nil
        )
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
