import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var loginService = LoginService.shared
    @State private var showLoginSheet = false
    @State private var loginSource: MusicSource = .qq
    @State private var cacheSizeText = ""
    @State private var kugouAuthProbeText = ""
    @State private var kugouLikedProbeText = ""
    @State private var kugouLoginProbeText = ""
    @State private var kugouExpired = false
    @State private var cacheCleared = false
    /// v133：退出确认——全仓清会话只有「退出」按钮
    /// 一处且无确认、紧挨「重新登录」，21:23 用户
    /// 退出后短信登录会话丢失（login ok/refresh ok
    /// 后 skip nosession）。退出必须二次确认。
    @State private var pendingLogout: MusicSource?
    /// v135：调试探针默认隐藏（用户要求）；点顶部
    /// 版本号行切换显隐，探针落盘照常、唤出即刷新。
    @State private var showDebugProbes = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 \(AppVersion.label)")
                            .font(.headline)
                        Spacer()
                        Text("JuheMusic iOS")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        showDebugProbes.toggle()
                        if showDebugProbes {
                            updateKugouProbes()
                        }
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
                                // v131：酷狗已过期（续期回
                                // 20018）显「已过期」点按直达
                                // 短信登录页；未过期也留
                                // 「重新登录」换 app token。
                                if source == .kugou {
                                    Button(kugouExpired
                                        ? "已过期，点此登录"
                                        : "重新登录") {
                                        KugouClient.shared
                                            .noteLoginTap(kugouExpired
                                                ? "settings tap expired-login"
                                                : "settings tap relogin")
                                        loginSource = .kugou
                                        showLoginSheet = true
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(kugouExpired
                                        ? .red : .accentColor)
                                }
                                Button("退出") {
                                    pendingLogout = source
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
                    // v135：调试探针默认隐藏，点版本号行
                    // 唤出（探针落盘照常）。
                    if showDebugProbes {
                        // v127：酷狗续期/收藏探针直显（首页诊断行
                        // v114 已删渲染，探针改露设置页酷狗行下；
                        // 只记事件与码，不含 token 值）。
                        Text(kugouAuthProbeText.isEmpty
                            ? "kg-auth 暂无记录" : kugouAuthProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(kugouLikedProbeText.isEmpty
                            ? "kg-liked 暂无记录" : kugouLikedProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // v131：短信登录探针第三行（只记事件
                        // 与码、手机号脱敏）。
                        Text(kugouLoginProbeText.isEmpty
                            ? "kg-login 暂无记录" : kugouLoginProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                updateKugouProbes()
            }
            .onAppear {
                updateCacheSize()
                updateKugouProbes()
            }
            // v132 根因修复：sheet 关闭不重触发本页
            // onAppear（本页从未消失），v131 登录完回
            // 设置页探针/过期标记全是 @State 旧值——
            // kg-login 显「暂无记录」不等于没写。真值表：
            // | 事件 | 探针刷新 |
            // | sheet 关闭 | onDismiss 刷新 |
            // | 会话变更（登录落盘） | onChange 刷新 |
            // | 切回设置标签 | onAppear 刷新 |
            // v133：v132 真机闪退，移除 onChange(sessions)
            // 排除 SwiftUI 更新环嫌疑；探针刷新靠
            // onDismiss + onAppear 两路（登录落盘在
            // sheet 内完成，关闭即刷新，覆盖原场景）。
            .confirmationDialog(
                "退出该账号？退出后需重新登录。",
                isPresented: Binding(
                    get: { pendingLogout != nil },
                    set: { if !$0 { pendingLogout = nil } }),
                titleVisibility: .visible
            ) {
                Button("退出", role: .destructive) {
                    if let source = pendingLogout {
                        if source == .kugou {
                            KugouClient.shared.noteLoginTap(
                                "session cleared logout-confirm")
                        }
                        sessionStore.clear(source)
                    }
                    pendingLogout = nil
                }
                Button("取消", role: .cancel) {
                    pendingLogout = nil
                }
            }
            .sheet(isPresented: $showLoginSheet, onDismiss: {
                loginService.cancel()
                updateKugouProbes()
            }) {
                QRLoginView(loginService: loginService)
                    .onAppear { loginService.startLogin(source: loginSource) }
            }
        }
    }

    private func updateKugouProbes() {
        kugouAuthProbeText =
            KugouClient.shared.lastTokenRefreshProbe
        kugouLikedProbeText =
            KugouClient.shared.lastLikedFetchProbe
        kugouLoginProbeText =
            KugouClient.shared.lastLoginProbe
        kugouExpired =
            KugouClient.shared.kugouTokenExpiredFlag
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
