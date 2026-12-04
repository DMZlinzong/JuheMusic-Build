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
    @State private var showQishuiWebLogin = false
    @State private var qishuiLogURL: URL?
    @State private var qishuiLogError = false
    @State private var qishuiBinding = ""
    @State private var qishuiWebName = ""
    @State private var qishuiBindingMessage = ""
    @State private var showQishuiConfirmation = false
    @State private var checkingQishuiWebAccount = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v124")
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
                    // v113：汽水数据面切回开放面——登录主入口
                    // 改回抖音 OAuth 扫码（复用上方 showLoginSheet
                    // + loginSource=.qishui → QRLoginView →
                    // LoginService.qishuiLoginFlow，唯一能签发
                    // 开放面 record 的链，见 V113-NOTES 审计）。
                    // v114（正式版清理）：汽水只留这一条在用
                    // 入口——「网页登录」（passport 收割）与
                    // 「原生扫码」（auth-v6）两按钮、仅 passport
                    // 在场时的昵称/双清中间态、PC码型探针整行
                    // 全部删除；行状态只认 record 会话：可用
                    // 显示账号 + 退出（只清 record 会话），
                    // 否则只出「登录」。
                    HStack {
                        Text("汽水音乐")
                        Spacer()
                        if let qishuiSession = sessionStore.session(
                               for: .qishui),
                           QishuiRecord(session: qishuiSession).isUsable {
                            Text(qishuiSession.displayName
                                ?? qishuiSession.accountID)
                                .foregroundStyle(.secondary)
                            Button("退出") {
                                sessionStore.clear(.qishui)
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
                }

                Section("汽水收藏") {
                    if SessionStore.shared.isLoggedIn(.qishui) {
                        Button("汽水官网登录") { showQishuiWebLogin = true }
                        Button("核对并启用官网账号") {
                            Task { await prepareQishuiConfirmation() }
                        }
                        .disabled(checkingQishuiWebAccount)
                        if !qishuiBindingMessage.isEmpty {
                            Text(qishuiBindingMessage).font(.caption)
                        }
                        if qishuiClient.ticketExpired {
                            Button("重新扫码登录汽水") {
                                loginSource = .qishui
                                showLoginSheet = true
                            }
                        }
                    }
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
            .alert("确认汽水官网账号", isPresented: $showQishuiConfirmation) {
                Button("确认同一账号") {
                    if let record = DefaultMusicSourceAPI.qishuiOpenRecord(),
                       qishuiClient.confirmWebAccount(binding: qishuiBinding, scanUID: record.uid) {
                        qishuiBindingMessage = "已启用官网账号，请重试播放和收藏"
                    } else {
                        qishuiBindingMessage = "账号已变化，请重新核对"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                let scanName = sessionStore.session(for: .qishui)?.displayName ?? "当前扫码账号"
                Text("扫码账号：\(scanName)\n官网账号：\(qishuiWebName)\n确认两者是同一个汽水账号后，再启用官网播放及收藏操作。")
            }
            .sheet(isPresented: $showQishuiWebLogin) {
                QishuiWebLoginView()
            }
            .sheet(isPresented: $showLoginSheet, onDismiss: {
                loginService.cancel()
            }) {
                QRLoginView(loginService: loginService)
                    .onAppear { loginService.startLogin(source: loginSource) }
            }
        }
    }

    @MainActor
    private func prepareQishuiConfirmation() async {
        guard let record = DefaultMusicSourceAPI.qishuiOpenRecord() else { return }
        checkingQishuiWebAccount = true
        defer { checkingQishuiWebAccount = false }
        qishuiBindingMessage = ""
        do {
            let profile = try await qishuiClient.webAccountConfirmation(record: record)
            qishuiBinding = profile.binding
            qishuiWebName = profile.name
            showQishuiConfirmation = true
        } catch {
            qishuiBindingMessage = error.localizedDescription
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

