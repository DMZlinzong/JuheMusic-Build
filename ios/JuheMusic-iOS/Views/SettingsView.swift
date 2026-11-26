import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @State private var showLoginPlaceholder = false
    @State private var loginSourceName = ""
    @State private var cacheSizeText = ""
    @State private var cacheCleared = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v1")
                            .font(.headline)
                        Spacer()
                        Text("JuheMusic iOS")
                            .foregroundStyle(.secondary)
                    }
                    Text("iOS 版独立计数，从 v1 开始；与安卓手机版的 v6、车机版的 v1 各数各的。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("音乐账号") {
                    ForEach(MusicSource.allCases) { source in
                        HStack {
                            Text(source.displayName)
                            Spacer()
                            if sessionStore.isLoggedIn(source) {
                                Text("已登录")
                                    .foregroundStyle(.secondary)
                                Button("退出") {
                                    sessionStore.clear(source)
                                }
                                .buttonStyle(.borderless)
                            } else {
                                Button("登录") {
                                    loginSourceName = source.displayName
                                    showLoginPlaceholder = true
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    Text("登录后下载与播放走你自己的账号会话；账号密码只在登录那一刻用，不存在 App 里。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("播放缓存") {
                    HStack {
                        Text("缓存大小")
                        Spacer()
                        Text(cacheSizeText)
                            .foregroundStyle(.secondary)
                    }
                    Button("清除播放缓存") {
                        clearCache()
                    }
                    if cacheCleared {
                        Text("已清除")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("关于") {
                    Text("聚合音乐 iOS 版 v1：QQ音乐、网易云搜索与播放，推荐，歌词同步，下载三选一，打开 App 继续上次播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("不含：方向盘切歌、开机自动播放、车机 HUD——这些是安卓/车机专属，iOS 没有。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .task { updateCacheSize() }
            .onAppear { updateCacheSize() }
            .alert("登录功能待联调", isPresented: $showLoginPlaceholder) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("\(loginSourceName)的扫码登录还没有接好：需要先按 README §音源请求核对清单把登录接口对上。登录态接好之前，播放与下载走未登录的公开请求。")
            }
        }
    }

    private func updateCacheSize() {
        let url = PlaybackCache.shared.directory
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        let total = urls.reduce(Int64(0)) { sum, fileURL in
            sum + FileSizeHelper.size(of: fileURL)
        }
        cacheSizeText = total < 1024 * 1024
            ? String(format: "%.1f KB", Double(total) / 1024)
            : String(format: "%.1f MB", Double(total) / (1024 * 1024))
    }

    private func clearCache() {
        let url = PlaybackCache.shared.directory
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for fileURL in urls {
            try? FileManager.default.removeItem(at: fileURL)
        }
        cacheCleared = true
        updateCacheSize()
    }
}
