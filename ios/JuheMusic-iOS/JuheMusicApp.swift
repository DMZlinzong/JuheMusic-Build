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
struct ContentView: View {
    @EnvironmentObject private var playback: PlaybackService
    @State private var showPlayer = false

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                HomeView()
                    .tabItem { Label("首页", systemImage: "house") }
                DownloadsView()
                    .tabItem { Label("下载", systemImage: "arrow.down.circle") }
                SettingsView()
                    .tabItem { Label("设置", systemImage: "gearshape") }
            }
            // 迷你条贴底、tab bar 在它上方：无歌时 MiniPlayerBar 是 EmptyView（零高度），
            // TabView 占满屏；有歌时迷你条占自身高度，tab bar 始终可见可点。
            // 注意：.safeAreaInset(edge: .bottom) 不能直接挂 TabView——它会叠在 tab bar
            // 位置上把它盖住（v11 真机证实）。
            MiniPlayerBar(showPlayer: $showPlayer)
        }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerView()
        }
    }
}
