import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var loginService = LoginService.shared
    @StateObject private var qishuiClient = QishuiClient.shared
    @State private var showLoginSheet = false
    @State private var showPassportLogin = false
    @State private var showAuthV6Login = false
    @State private var loginSource: MusicSource = .qq
    @State private var cacheSizeText = ""
    @State private var cacheCleared = false
    @State private var pcProbeRunning = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v101")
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
                    // v35（ITEM F）：本区只留三平台登录/退出行——
                    // 过期重扫行与说明小字全部删除（汽水过期状态
                    // 仍在首页诊断与搜索列明示，不在本区重复）。
                    // v86（汽水合并一行，用户拍板）：汽水只剩
                    // 这一个行——原生登录即汽水登录。标题「汽
                    // 水音乐」，状态只看原生（passport）：显
                    // 示 /me 昵称（无昵称退「已登录」）；开放
                    // 面记录过期/缺失绝不影响本行显示。唯一入
                    // 口 = 网页登录（原生收割）；退出同时清原
                    // 生 Cookie 与开放面记录显示状态。
                    HStack {
                        Text("汽水音乐")
                        Spacer()
                        if qishuiClient.passportLoggedIn {
                            Text(qishuiClient.passportNickname
                                ?? "已登录")
                                .foregroundStyle(.secondary)
                            Button("退出") {
                                qishuiClient.clearPassportLogin()
                                sessionStore.clear(.qishui)
                            }
                            .buttonStyle(.borderless)
                        } else {
                            // v98：仍是一行两个入口——网页
                            // 登录（既有收割）+ 扫码登录
                            // （auth-v6 passport 签名扫码，
                            // 见 QishuiAuthV6.swift）。
                            Button("网页登录") {
                                showPassportLogin = true
                            }
                            .buttonStyle(.borderless)
                            Button("扫码登录") {
                                showAuthV6Login = true
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .sheet(isPresented: $showPassportLogin) {
                        QishuiWebLoginView()
                    }
                    .sheet(isPresented: $showAuthV6Login) {
                        QishuiAuthV6LoginView()
                    }
                    // v96：PC 码型探针（最后一查）——逐字复刻
                    // Mineradio 的 PC 取码请求，只判回包码型，
                    // 不扫码、不动登录态；登录与否都可点。结论
                    // 就地显示且落盘（lastPcCodeProbe），重启
                    // 回来仍在。
                    HStack {
                        Button("PC码型探针") {
                            pcProbeRunning = true
                            Task {
                                _ = await qishuiClient
                                    .probePcQrCodeType()
                                pcProbeRunning = false
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(pcProbeRunning)
                        Spacer()
                        if pcProbeRunning {
                            Text("取码中…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !qishuiClient.lastPcCodeProbe.isEmpty {
                        Text(qishuiClient.lastPcCodeProbe)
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
                // v86：老原生会话没存昵称时补拉一次 /me。
                await qishuiClient.refreshPassportProfileIfNeeded()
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

