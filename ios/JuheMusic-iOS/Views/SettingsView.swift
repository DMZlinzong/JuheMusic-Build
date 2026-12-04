import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var loginService = LoginService.shared
    @ObservedObject private var qishuiClient = QishuiClient.shared
    @State private var showLoginSheet = false
    @State private var loginSource: MusicSource = .qq
    @State private var cacheSizeText = ""
    @State private var cacheCleared = false
    @State private var qishuiLogURL: URL?
    @State private var qishuiLogError = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v126")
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
                    // v86（汽水合并一行）：汽水不在此循环出
                    // 行——开放面记录行删除，只留下方原生合
                    // 并行作为唯一汽水登录。
                    ForEach(MusicSource.allCases.filter {
                        $0 != .qishui
                    }) { source in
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
                    HStack {
                        Text("汽水音乐")
                        Spacer()
                        if let session = sessionStore.session(for: .qishui),
                           QishuiRecord(session: session).isUsable {
                            Text(session.displayName ?? session.accountID)
                                .foregroundStyle(.secondary)
                            Button("重新授权") {
                                loginSource = .qishui
                                showLoginSheet = true
                            }
                            .buttonStyle(.borderless)
                            Button("退出") {
                                sessionStore.clear(.qishui)
                                qishuiClient.clearPassportLogin()
                            }
                            .buttonStyle(.borderless)
                        } else {
                            Button("登录") {
                                loginSource = .qishui
                                showLoginSheet = true
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if qishuiClient.ticketExpired {
                        Text("汽水授权已失效。重新授权后即可刷新和添加收藏。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("汽水收藏") {
                    Button("生成汽水收藏日志") {
                        let file = FileManager.default.temporaryDirectory
                            .appendingPathComponent("汽水收藏日志-\(UUID().uuidString.prefix(8)).txt")
                        do {
                            try QishuiClient.shared.favoriteDiagnosticReport
                                .write(to: file, atomically: true, encoding: .utf8)
                            qishuiLogURL = file
                        } catch {
                            qishuiLogError = true
                        }
                    }
                    if let qishuiLogURL {
                        ShareLink(item: qishuiLogURL) { Label("分享或存储日志", systemImage: "square.and.arrow.up") }
                    }
                    if qishuiLogError {
                        Text("日志保存失败，请重试").font(.caption)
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
            .task {
                updateCacheSize()
            }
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

