import SwiftUI

/// App 入口。
/// 启动时恢复一次上次播放（PlaybackService.restoreFromSnapshotIfNeeded，
/// 每进程只恢复一次；队列为空时什么都不做）。
/// 进后台时立即写一次播放快照，保证下次打开能续播。
@main
struct JuheMusicApp: App {
    @StateObject private var sessionStore = SessionStore.shared
    @StateObject private var queueStore = QueueStore.shared
    @StateObject private var playbackService: PlaybackService
    @StateObject private var downloadService: DownloadService

    @Environment(\.scenePhase) private var scenePhase

    init() {
        let api = DefaultMusicSourceAPI()
        let resolver = AudioSourceResolver(api: api)
        _playbackService = StateObject(wrappedValue: PlaybackService(resolver: resolver, api: api))
        _downloadService = StateObject(wrappedValue: DownloadService(resolver: resolver, api: api))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sessionStore)
                .environmentObject(queueStore)
                .environmentObject(playbackService)
                .environmentObject(downloadService)
                .task {
                    await playbackService.restoreFromSnapshotIfNeeded()
                }
                .onOpenURL { url in
                    // QQ SDK 一键登录的回调入口（v7 占位，未接通）。
                    // 接通后：TencentOAuth 收到 tencent<appid>://  scheme 的回调，在此把
                    // accessToken/openId 交给 LoginService.qqSDKLogin 换会话；目前无 appid
                    // 与 SDK，任何 URL 都直接忽略，不影响其他流程。
                    _ = url
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        playbackService.persistProgress(force: true)
                    }
                }
        }
    }
}

/// 根视图：三个 Tab（首页 / 下载 / 设置）+ 底部迷你播放条。
/// iPhone 与 iPad 共用同一套 Tab 结构；各页内部按 horizontalSizeClass 自适应。
/// v14：系统 tab bar 是悬浮胶囊（iOS 27.3），safeAreaInset 不管挂 TabView 还是挂
/// 每页根视图都会与播放条重叠（v11/v13 两次实证），VStack 则是播放条在 tab bar
/// 下方（v12）。所以不用系统 tab bar：TabView 保留（各页 NavigationStack 状态
/// 不丢）但用 .toolbar(.hidden, for: .tabBar) 藏掉它，底部改成 VStack 里的确定性
/// 布局——内容 → MiniPlayerBar → 自定义 tab 行。三段全是普通顺序排列，零重叠
/// 可能；tab 行贴底可点；无歌时 MiniPlayerBar 是 EmptyView（零高度）。
struct ContentView: View {
    @EnvironmentObject private var playback: PlaybackService
    @State private var showPlayer = false
    @State private var selectedTab = 0

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $selectedTab) {
                HomeView()
                    .tag(0)
                DownloadsView()
                    .tag(1)
                SettingsView()
                    .tag(2)
            }
            .toolbar(.hidden, for: .tabBar)
            // 迷你条直接在 tab 行上方；无歌时零高度。
            MiniPlayerBar(showPlayer: $showPlayer)
            // 自定义 tab 行：贴底，三段按钮切 tab。
            customTabBar
        }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerView()
        }
    }

    private var customTabBar: some View {
        HStack(spacing: 0) {
            tabButton(title: "首页", systemImage: "house", index: 0)
            tabButton(title: "下载", systemImage: "arrow.down.circle", index: 1)
            tabButton(title: "设置", systemImage: "gearshape", index: 2)
        }
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private func tabButton(title: String, systemImage: String, index: Int) -> some View {
        Button { selectedTab = index } label: {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.title3)
                Text(title)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(selectedTab == index ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
    }
}
