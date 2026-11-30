import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var loginService = LoginService.shared
    @StateObject private var qishuiClient = QishuiClient.shared
    @State private var showLoginSheet = false
    @State private var showPassportLogin = false
    @State private var loginSource: MusicSource = .qq
    @State private var cacheSizeText = ""
    @State private var cacheCleared = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v72")
                            .font(.headline)
                        Spacer()
                        Text("JuheMusic iOS")
                            .foregroundStyle(.secondary)
                    }
                    Text("iOS 版独立计数，从 v1 开始；与安卓手机版的 v6、车机版的 v12 各数各的。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("音乐账号") {
                    ForEach(MusicSource.allCases) { source in
                        HStack {
                            Text(source.displayName)
                            Spacer()
                            if let session = sessionStore.session(for: source),
                               sessionStore.isLoggedIn(source) {
                                Text(session.displayName ?? session.accountID)
                                    .foregroundStyle(.secondary)
                                Button("退出") {
                                    sessionStore.clear(source)
                                }
                                .buttonStyle(.borderless)
                            } else {
                                Button("登录") {
                                    loginSource = source
                                    showLoginSheet = true
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    // v35（ITEM F）：本区只留三平台登录/退出行——
                    // 过期重扫行与说明小字全部删除（汽水过期状态
                    // 仍在首页诊断与搜索列明示，不在本区重复）。
                    // v72：汽水 passport 原生登录行（独立于上
                    // 面的开放面登录：会话存 Keychain 新键，
                    // 只为原生面取消收藏探路；退出只清原生
                    // Cookie，绝不动开放面登录/退出与状态）。
                    HStack {
                        Text("汽水音乐·原生")
                        Spacer()
                        if qishuiClient.passportLoggedIn {
                            Text("已登录")
                                .foregroundStyle(.secondary)
                            Button("退出原生登录") {
                                qishuiClient.clearPassportLogin()
                            }
                            .buttonStyle(.borderless)
                        } else {
                            Button("扫码登录") {
                                showPassportLogin = true
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .sheet(isPresented: $showPassportLogin) {
                        QishuiPassportLoginView()
                    }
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

            }
            .navigationTitle("设置")
            .task { updateCacheSize() }
            .onAppear { updateCacheSize() }
            .sheet(isPresented: $showLoginSheet, onDismiss: {
                loginService.cancel()
            }) {
                QRLoginView(loginService: loginService)
                    .onAppear { loginService.startLogin(source: loginSource) }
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

