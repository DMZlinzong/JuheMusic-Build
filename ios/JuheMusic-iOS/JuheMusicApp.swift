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
/// v13：迷你条放在每个 tab 页的底部 inset 里（不是 TabView 上、不是 VStack 底部），
/// 这样它落在 tab bar 上方、tab bar 贴底。原因见 V13-NOTES.md Step 0：
/// TabView 给每页的安全区已扣掉 tab bar 高度，页的底部 inset 自然在 tab bar 之上；
/// 而 v11 把 inset 直接挂 TabView 上会盖住 tab bar，v12 的 VStack 则把播放条放到了 tab bar 下方。
struct ContentView: View {
    @EnvironmentObject private var playback: PlaybackService
    @State private var showPlayer = false

    var body: some View {
        TabView {
            HomeView()
                .safeAreaInset(edge: .bottom) { MiniPlayerBar(showPlayer: $showPlayer) }
                .tabItem { Label("首页", systemImage: "house") }
            DownloadsView()
                .safeAreaInset(edge: .bottom) { MiniPlayerBar(showPlayer: $showPlayer) }
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }
            SettingsView()
                .safeAreaInset(edge: .bottom) { MiniPlayerBar(showPlayer: $showPlayer) }
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerView()
        }
    }
}
