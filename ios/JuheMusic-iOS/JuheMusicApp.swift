import SwiftUI

/// iOS 版标签唯一来源（设置页版本号行与 launch
/// 探针共读，防 v133 写死 launch v133 漂移）。
enum AppVersion {
    static let label = "v147"
}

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
        // v126：首启一次性清老版本下载重复缓存，再执行
        // 播放缓存 10 MB 上限；都在 resolver 创建之前，
        // 只动 Caches/JuheMusicAudio，不动下载目录。
        PlaybackCache.shared.purgeLegacyDuplicatesOnce()
        PlaybackCache.shared.enforceCacheLimit()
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
                    // v133：启动留痕——v132 真机闪退无
                    // 确切崩溃点；本行进 kg-login 链。
                    // v135：版本号动态读 AppVersion.label，
                    // 不再写死（此前恒 launch v133）。
                    KugouClient.shared
                        .noteLoginTap("launch \(AppVersion.label)")
                    await playbackService.restoreFromSnapshotIfNeeded()
                    // v131：酷狗冷启动补刷（距上次续期/
                    // 登录成功 >24h 且 token 在手才刷，
                    // 不等过期；判定真值表见 KugouClient）。
                    await KugouClient.shared
                        .refreshKugouIfStaleOnColdStart()
                    // v147：概念版续期+每日免费 VIP 自动领；
                    // 咪咕 pacmtoken 校验续期；汽水每日签到。
                    await KugouLiteClient.shared
                        .refreshAndClaimDailyIfNeeded()
                    await MiguClient.shared.validateTokenIfNeeded()
                    await SodaClient.shared.claimDailyIfNeeded()
                }
                .onOpenURL { url in
                    // QQ SDK 一键登录的回调入口（v7 占位，未接通）。
                    // 接通后：TencentOAuth 收到 tencent<appid>://  scheme 的回调，在此把
                    // accessToken/openId 交给 LoginService.qqSDKLogin 换会话；目前无 appid
                    // 与 SDK，任何 URL 都直接忽略，不影响其他流程。
                    _ = url
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .background {
                        playbackService.persistProgress(force: true)
                    }
                }
        }
    }
}

/// v90：全 App 全局提示浮层（登录成功等跨页确认用）。
/// 此前 iOS 侧只有收藏专用的 FavoritesState.failureNotice
/// （仅在首页收藏区 / 播放页渲染），登录页验证通即关页、
/// 成功确认无处可去（v89 设备实证：网易网页登录成功后
/// App 无任何提示）。本类同 FavoritesState 口径：shared
/// 单例 + 主线程派发 + 4 秒自动消失（新提示顶替旧的，
/// generation 防旧计时器误清新提示）。渲染点在
/// ContentView 根层顶部浮层。
final class AppNotice: ObservableObject {
    static let shared = AppNotice()

    @Published private(set) var text: String?
    private var generation = 0

    private init() {}

    func show(_ message: String) {
        if Thread.isMainThread {
            apply(message)
        } else {
            Task { @MainActor in self.apply(message) }
        }
    }

    /// 只在主线程调用（show 已派发）。
    private func apply(_ message: String) {
        text = message
        generation += 1
        let mine = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self.generation == mine {
                self.text = nil
            }
        }
    }
}

/// 根视图：三个 Tab（首页 / 下载 / 设置）+ 底部迷你播放条。
/// iPhone 与 iPad 共用同一套 Tab 结构；各页内部按 horizontalSizeClass 自适应。
/// v15：不再用系统 TabView——iOS 27.3 的悬浮胶囊 tab bar 用
/// .toolbar(.hidden, for: .tabBar) 藏不掉背景（v14 实证：空胶囊漂在屏幕中部，
/// 等于两个导航栏）。改手动切换：三页常驻 ZStack（NavigationStack 与滚动
/// 状态不丢），只显示选中页，其余 opacity 0 + 不接手势 + 旁白隐藏。
/// 系统 tab bar 已不在层级里，幽灵胶囊无从产生；底部恰好一个自定义 tab 行。
struct ContentView: View {
    @EnvironmentObject private var playback: PlaybackService
    @StateObject private var appNotice = AppNotice.shared
    @State private var showPlayer = false
    @State private var selectedTab = 0

    var body: some View {
        // v138：背景全页面应用（用户 12-15 定版）——
        // 根层垫自定义背景，三标签页+迷你卡+标签栏
        // 全在同一张图上；浮窗/播放页等独立呈示层
        // 各自再挂 CustomBackgroundView（同图同效果）。
        ZStack {
            CustomBackgroundView()
            VStack(spacing: 0) {
            ZStack {
                HomeView(isActiveTab: selectedTab == 0)
                    .opacity(selectedTab == 0 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 0)
                    .accessibilityHidden(selectedTab != 0)
                DownloadsView(isActive: selectedTab == 1)
                    .opacity(selectedTab == 1 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 1)
                    .accessibilityHidden(selectedTab != 1)
                SettingsView()
                    .opacity(selectedTab == 2 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 2)
                    .accessibilityHidden(selectedTab != 2)
            }
            // v34（ITEM 6）：三页各自带 NavigationStack/List，都是
            // 贪婪高度的子视图——显式把页面区封顶为剩余空间，并给
            // 迷你播放卡与标签栏 layoutPriority(1)，保证卡在任何
            // 标签页都不被页面内容挤出屏幕。卡片本体自 v15 起就在
            // 根容器（不在 HomeView 内，全仓仅此一处），播放页
            // fullScreenCover 同样挂根层——任何标签页点卡都能打开。
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 迷你条直接在 tab 行上方；无歌时零高度。
            MiniPlayerBar(showPlayer: $showPlayer)
                .layoutPriority(1)
            // 自定义 tab 行：贴底，三段按钮切 tab。
            customTabBar
                .layoutPriority(1)
        }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerView()
        }
        // v90：全局提示浮层（AppNotice）——根层顶部胶囊，
        // 不接手势；登录成功等跨页确认从这里出。
        .overlay(alignment: .top) {
            if let notice = appNotice.text {
                Text(notice)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlass(in: Capsule())
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .transition(
                        .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25),
                   value: appNotice.text)
        }
    }

    /// v15：自定义 tab 行浮成系统同款玻璃胶囊（与系统悬浮导航栏同形），贴底可点。
    private var customTabBar: some View {
        HStack(spacing: 0) {
            tabButton(title: "首页", systemImage: "house", index: 0)
            tabButton(title: "下载", systemImage: "arrow.down.circle", index: 1)
            tabButton(title: "设置", systemImage: "gearshape", index: 2)
        }
        .padding(.vertical, 8)
        .liquidGlass(in: Capsule())
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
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

/// v15：液态玻璃（iOS 26+ 的 Liquid Glass）。部署目标是 iOS 16，所以必须
/// #available 守卫：iOS 26+ 用 .glassEffect，低版本（含 iOS 16）回退 .ultraThinMaterial。
/// 用在迷你播放条（圆角卡片）与自定义 tab 行（胶囊）上。
extension View {
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial)
        }
    }

    /// v146：液态玻璃全透明版（定位浮窗小钮）。iOS 26+ 用
    /// .clear 玻璃，低版本（含 iOS 16）回退 ultraThinMaterial
    /// 并按形状裁切，不崩。
    @ViewBuilder
    func liquidGlassClear<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.clear, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }
}
