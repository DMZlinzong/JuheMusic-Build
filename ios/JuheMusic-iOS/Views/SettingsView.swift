import SwiftUI
import PhotosUI
import UIKit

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
    @State private var sodaAuthProbeText = ""
    @State private var sodaLikedProbeText = ""
    @State private var sodaLoginProbeText = ""
    @State private var sodaExpired = false
    @State private var kglAuthProbeText = ""
    @State private var kglLikedProbeText = ""
    @State private var kglLoginProbeText = ""
    @State private var kglExpired = false
    @State private var mgAuthProbeText = ""
    @State private var mgLikedProbeText = ""
    @State private var mgLoginProbeText = ""
    @State private var mgExpired = false
    @State private var cacheCleared = false
    /// v133：退出确认——全仓清会话只有「退出」按钮
    /// 一处且无确认、紧挨「重新登录」，21:23 用户
    /// 退出后短信登录会话丢失（login ok/refresh ok
    /// 后 skip nosession）。退出必须二次确认。
    @State private var pendingLogout: MusicSource?
    /// v135：调试探针默认隐藏（用户要求）；点顶部
    /// 版本号行切换显隐，探针落盘照常、唤出即刷新。
    @State private var showDebugProbes = false
    /// v137：自定义背景（用户 12-14 23:47 追加，安卓手机版
    /// 同口径：位置/大小/模糊/罩子浓度全由用户调、可恢复
    /// 默认；首页与推荐浮窗同图同效果；文字随背景明暗变色）。
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    /// v138：背景设置独立浮窗开关（用户 12-15 定版：
    /// 不在设置页里摊五滑杆，点入口开浮窗带预览调）。
    @State private var showBackgroundSheet = false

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
                    .themedRowBackground()
                    .adaptiveBackgroundText()
                    Text("iOS 版独立计数，从 v1 开始；与安卓手机版的 v6、车机版的 v12 各数各的。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .themedRowBackground()
                        .adaptiveBackgroundText()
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
                                // v140：汽水过期（业务码
                                // 1000016）红字重登；未过期
                                // 留「重新登录」换会话。
                                if source == .qishui {
                                    Button(sodaExpired
                                        ? "已过期，点此登录"
                                        : "重新登录") {
                                        loginSource = .qishui
                                        showLoginSheet = true
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(sodaExpired
                                        ? .red : .accentColor)
                                }
                                if source == .kugouLite {
                                    Button(kglExpired
                                        ? "已过期，点此登录"
                                        : "重新登录") {
                                        loginSource = .kugouLite
                                        showLoginSheet = true
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(kglExpired
                                        ? .red : .accentColor)
                                }
                                if source == .migu {
                                    Button(mgExpired
                                        ? "已过期，点此登录"
                                        : "重新登录") {
                                        loginSource = .migu
                                        showLoginSheet = true
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(mgExpired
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
                        .themedRowBackground()
                        .adaptiveBackgroundText()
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
                        // v140：汽水探针三行（sq- 前缀，
                        // 同默认隐藏口径，只记事件/码/首数）。
                        Text(sodaAuthProbeText.isEmpty
                            ? "sq-auth 暂无记录" : sodaAuthProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(sodaLikedProbeText.isEmpty
                            ? "sq-liked 暂无记录" : sodaLikedProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(sodaLoginProbeText.isEmpty
                            ? "sq-login 暂无记录" : sodaLoginProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // v147：概念版/咪咕探针各三行。
                        Text(kglAuthProbeText.isEmpty
                            ? "kgl-auth 暂无记录" : kglAuthProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(kglLikedProbeText.isEmpty
                            ? "kgl-liked 暂无记录" : kglLikedProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(kglLoginProbeText.isEmpty
                            ? "kgl-login 暂无记录" : kglLoginProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(mgAuthProbeText.isEmpty
                            ? "mg-auth 暂无记录" : mgAuthProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(mgLikedProbeText.isEmpty
                            ? "mg-liked 暂无记录" : mgLikedProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(mgLoginProbeText.isEmpty
                            ? "mg-login 暂无记录" : mgLoginProbeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .themedRowBackground()
                            .adaptiveBackgroundText()
                    }
                }

                // v138：背景图只留一行入口，点开独立
                // 浮窗（预览示意图+选图+五滑杆+恢复默认），
                // 不再在设置页里摊开显示。
                Section("背景图") {
                    Button {
                        showBackgroundSheet = true
                    } label: {
                        HStack {
                            Text("背景图")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(backgroundStore.image == nil
                                ? "未设置" : "已设置")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .themedRowBackground()
                    .adaptiveBackgroundText()
                }

                Section("播放缓存") {
                    HStack {
                        Text("缓存大小")
                        Spacer()
                        Text(cacheSizeText)
                            .foregroundStyle(.secondary)
                    }
                    .themedRowBackground()
                    .adaptiveBackgroundText()
                    Button("清除播放缓存") {
                        clearCache()
                    }
                    .themedRowBackground()
                    if cacheCleared {
                        Text("已清除")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .themedRowBackground()
                            .adaptiveBackgroundText()
                    }
                }

            }
            .navigationTitle("设置")
            // v138：背景全页面应用——设置页同背景，
            // List 自带底色隐藏、行底半透明（见
            // themedRowBackground），文字随背景变色。
            .scrollContentBackground(.hidden)
            .background { CustomBackgroundView() }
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
                        if source == .qishui {
                            SodaClient.shared.clearExpiredFlag()
                            sodaExpired = false
                        }
                        if source == .kugouLite {
                            KugouLiteClient.shared.clearExpiredFlag()
                            kglExpired = false
                        }
                        if source == .migu {
                            MiguClient.shared.clearExpiredFlag()
                            mgExpired = false
                        }
                        sessionStore.clear(source)
                    }
                    pendingLogout = nil
                }
                Button("取消", role: .cancel) {
                    pendingLogout = nil
                }
            }
            .sheet(isPresented: $showBackgroundSheet) {
                BackgroundSettingsSheet()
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
        // v140：汽水探针 + 过期标记同路刷新。
        sodaAuthProbeText = SodaClient.shared.lastAuthProbe
        sodaLikedProbeText = SodaClient.shared.lastLikedProbe
        sodaLoginProbeText = SodaClient.shared.lastLoginProbe
        sodaExpired = SodaClient.shared.expiredFlag
        kglAuthProbeText = KugouLiteClient.shared.lastAuthProbe
        kglLikedProbeText = KugouLiteClient.shared.lastLikedProbe
        kglLoginProbeText = KugouLiteClient.shared.lastLoginProbe
        kglExpired = KugouLiteClient.shared.expiredFlag
        mgAuthProbeText = MiguClient.shared.lastAuthProbe
        mgLikedProbeText = MiguClient.shared.lastLikedProbe
        mgLoginProbeText = MiguClient.shared.lastLoginProbe
        mgExpired = MiguClient.shared.expiredFlag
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

/// v137：自定义背景存储（用户 12-14 23:47 追加，安卓
/// 手机版同口径）。图片存 App 沙盒 Documents、参数存
/// UserDefaults，冷启动恢复；不上传、不碰账号数据。
/// 默认罩子 0.45 保文字可读；用户可调 0...0.9。
final class BackgroundStore: ObservableObject {
    static let shared = BackgroundStore()

    @Published private(set) var image: UIImage?
    @Published var offsetX: Double {
        didSet { defaults.set(offsetX, forKey: Keys.offsetX) }
    }
    @Published var offsetY: Double {
        didSet { defaults.set(offsetY, forKey: Keys.offsetY) }
    }
    @Published var scale: Double {
        didSet { defaults.set(scale, forKey: Keys.scale) }
    }
    @Published var blur: Double {
        didSet { defaults.set(blur, forKey: Keys.blur) }
    }
    @Published var overlay: Double {
        didSet { defaults.set(overlay, forKey: Keys.overlay) }
    }

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let offsetX = "bg.offsetX"
        static let offsetY = "bg.offsetY"
        static let scale = "bg.scale"
        static let blur = "bg.blur"
        static let overlay = "bg.overlay"
    }
    private static let defaultOverlay = 0.45

    /// 明暗采样网格（48×48 亮度 0...1），供文字变色
    /// 按行采样脚下背景；选图/冷启动时重建。
    private var luminanceGrid: [Float] = []
    private let gridSize = 48

    private var imageURL: URL {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        )[0].appendingPathComponent("custom-background.jpg")
    }

    private init() {
        offsetX = defaults.double(forKey: Keys.offsetX)
        offsetY = defaults.double(forKey: Keys.offsetY)
        let savedScale = defaults.double(forKey: Keys.scale)
        scale = savedScale > 0 ? savedScale : 1
        blur = defaults.double(forKey: Keys.blur)
        overlay = defaults.object(forKey: Keys.overlay) == nil
            ? Self.defaultOverlay
            : defaults.double(forKey: Keys.overlay)
        if let data = try? Data(contentsOf: imageURL),
           let loaded = UIImage(data: data) {
            image = loaded
            rebuildLuminanceGrid(from: loaded)
        }
    }

    /// 选图落盘：长边压到 2048 内再存 JPEG，防原图
    /// 十几 MB 占沙盒、冷启动解码慢。
    func setImage(data: Data) {
        guard let picked = UIImage(data: data) else { return }
        let maxSide: CGFloat = 2048
        let longest = max(picked.size.width, picked.size.height)
        var stored = picked
        if longest > maxSide {
            let ratio = maxSide / longest
            let newSize = CGSize(
                width: picked.size.width * ratio,
                height: picked.size.height * ratio)
            stored = UIGraphicsImageRenderer(size: newSize)
                .image { _ in
                    picked.draw(in: CGRect(origin: .zero, size: newSize))
                }
        }
        if let jpeg = stored.jpegData(compressionQuality: 0.85) {
            try? jpeg.write(to: imageURL, options: .atomic)
        }
        image = stored
        rebuildLuminanceGrid(from: stored)
    }

    /// 恢复默认：删图 + 参数回默认（罩子回 0.45，
    /// 其余归零/一倍），文字色随之回系统默认。
    func reset() {
        try? FileManager.default.removeItem(at: imageURL)
        image = nil
        luminanceGrid = []
        offsetX = 0
        offsetY = 0
        scale = 1
        blur = 0
        overlay = Self.defaultOverlay
    }

    private func rebuildLuminanceGrid(from image: UIImage) {
        let side = gridSize
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let cgImage = image.cgImage,
              let context = CGContext(
                data: &pixels, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            luminanceGrid = []
            return
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        // CGContext 原点在左下、行序自下而上，采样时
        // 按 v 翻转行号对齐屏幕坐标。
        luminanceGrid = (0..<(side * side)).map { index in
            let base = index * 4
            let r = Float(pixels[base]) / 255
            let g = Float(pixels[base + 1]) / 255
            let b = Float(pixels[base + 2]) / 255
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
    }

    /// 采样屏幕全局坐标点脚下的背景亮度（已乘罩子
    /// 衰减）；无图回 nil。变换链与 CustomBackgroundView
    /// 一致：scaledToFill 铺满 → scaleEffect → offset。
    /// 模糊不参与（网格本身粗采样近似模糊后明暗）。
    func luminance(atGlobalPoint point: CGPoint) -> Double? {
        guard let image, !luminanceGrid.isEmpty else { return nil }
        let screen = UIScreen.main.bounds.size
        guard screen.width > 0, screen.height > 0 else { return nil }
        let center = CGPoint(x: screen.width / 2, y: screen.height / 2)
        let clamped = CGPoint(
            x: min(max(point.x, 0), screen.width),
            y: min(max(point.y, 0), screen.height))
        let effectiveScale = max(scale, 0.01)
            * (1 + blur * 0.01)
        let local = CGPoint(
            x: (clamped.x - center.x - offsetX) / effectiveScale
                + center.x,
            y: (clamped.y - center.y - offsetY) / effectiveScale
                + center.y)
        // scaledToFill 显示尺寸与原点（居中裁切）。
        let imageAspect = image.size.width / max(image.size.height, 1)
        let screenAspect = screen.width / screen.height
        var displaySize = screen
        if imageAspect > screenAspect {
            displaySize.width = screen.height * imageAspect
        } else {
            displaySize.height = screen.width / imageAspect
        }
        let origin = CGPoint(
            x: (screen.width - displaySize.width) / 2,
            y: (screen.height - displaySize.height) / 2)
        let u = (local.x - origin.x) / displaySize.width
        let v = (local.y - origin.y) / displaySize.height
        let col = min(max(Int(u * Double(gridSize)), 0), gridSize - 1)
        // 网格行序自下而上：屏幕 v=0（顶部）对应最后一行。
        let rowFromTop = min(
            max(Int(v * Double(gridSize)), 0), gridSize - 1)
        let row = gridSize - 1 - rowFromTop
        let raw = Double(luminanceGrid[row * gridSize + col])
        return raw * (1 - overlay)
    }

    /// v138：预览示意图示例文字的明暗档——按图中心
    /// 亮度乘罩子衰减判定（与 AdaptiveBackgroundText
    /// 同阈值），无图回 nil（系统默认色）。
    var previewTextScheme: ColorScheme? {
        guard image != nil, !luminanceGrid.isEmpty else { return nil }
        let center = luminanceGrid[(gridSize / 2) * gridSize + gridSize / 2]
        let luminance = Double(center) * (1 - overlay)
        return luminance < 0.55 ? .dark : .light
    }
}

/// v137：自定义背景视图——首页与推荐浮窗共用同一
/// 实例口径（同图、同位置/大小/模糊/罩子）。无图时
/// 回系统底色，界面与此前一致。
struct CustomBackgroundView: View {
    @ObservedObject private var store = BackgroundStore.shared
    /// v138：预览示意图缩放比（预览框宽/屏宽）——
    /// 偏移与模糊按此比例缩，预览里看到的位置与
    /// 全屏一致；全屏使用恒为 1。
    var previewScale: Double = 1

    var body: some View {
        GeometryReader { geo in
            if let image = store.image {
                ZStack {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        // 模糊会透边：按模糊量额外放大盖边，
                        // 采样变换链同步此系数。
                        .scaleEffect(store.scale * (1 + store.blur * 0.01))
                        .offset(x: store.offsetX * previewScale,
                                y: store.offsetY * previewScale)
                        .blur(radius: store.blur * previewScale)
                    Color.black.opacity(store.overlay)
                }
                .clipped()
            } else {
                Color(.systemBackground)
            }
        }
        .ignoresSafeArea()
    }
}

/// v137：文字随背景明暗变色（用户 12-14 23:48 定版，
/// 安卓同口径）。档位：按行/按区块——本修饰器挂在
/// 行/卡片/标题上，按其中心点脚下背景亮度切该块
/// colorScheme（亮底深字、暗底浅字），滑动时中心点
/// 移动、采样跟随；逐字档 iOS 无现成通道，不做。
/// 真值表：
/// | 背景 | 亮度(乘罩后) | 文字 |
/// | 无图 | — | 系统默认 |
/// | 暗底 | < 0.50 | 浅字（dark scheme） |
/// | 亮底 | > 0.60 | 深字（light scheme） |
/// | 中间带 | 0.50...0.60 | 保持上一档（防滑动闪烁） |
struct AdaptiveBackgroundText: ViewModifier {
    @ObservedObject private var store = BackgroundStore.shared
    @Environment(\.colorScheme) private var systemScheme
    @State private var scheme: ColorScheme?

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, scheme ?? systemScheme)
            .background {
                GeometryReader { geo in
                    Color.clear
                        .onAppear { update(frame: geo.frame(in: .global)) }
                        .onChange(of: geo.frame(in: .global).midY) { _ in
                            update(frame: geo.frame(in: .global))
                        }
                        .onChange(of: store.overlay) { _ in
                            update(frame: geo.frame(in: .global))
                        }
                        .onChange(of: store.image == nil) { _ in
                            update(frame: geo.frame(in: .global))
                        }
                }
            }
    }

    private func update(frame: CGRect) {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let luminance = store.luminance(atGlobalPoint: center)
        else {
            scheme = nil
            return
        }
        if luminance < 0.50 {
            scheme = .dark
        } else if luminance > 0.60 {
            scheme = .light
        }
        // 中间带保持上一档；首帧落中间带按 0.55 分界。
        else if scheme == nil {
            scheme = luminance < 0.55 ? .dark : .light
        }
    }
}

extension View {
    /// v137：挂在行/卡片/标题上，文字随脚下背景明暗变色。
    func adaptiveBackgroundText() -> some View {
        modifier(AdaptiveBackgroundText())
    }
}


/// v138：背景设置独立浮窗（用户 12-15 定版）——顶部
/// 实时预览示意图（手机框比例，背景按当前位置/大小/
/// 模糊/罩子渲染，叠示例标题与歌曲行看文字变色），
/// 下方选图+五滑杆+恢复默认，调参预览即时跟随。
/// 真值表：
/// | 状态 | 预览 | 控件 |
/// | 未选图 | 系统底色+示例字 | 只显选图+说明 |
/// | 已选图 | 图+罩子+示例字变色 | 更换/五滑杆/恢复默认 |
/// | 恢复默认 | 回系统底色 | 回未选图态 |
struct BackgroundSettingsSheet: View {
    @ObservedObject private var store = BackgroundStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var pickerItem: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    preview
                    if store.image == nil {
                        Text("选一张图作全 App 背景，位置、大小、模糊、罩子浓度都可调，文字会随背景明暗自动变色。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    PhotosPicker(
                        selection: $pickerItem,
                        matching: .images
                    ) {
                        Text(store.image == nil
                            ? "选择背景图" : "更换背景图")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.secondary.opacity(0.15))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    if store.image != nil {
                        slider("横向位置", value: $store.offsetX,
                               range: -200...200)
                        slider("纵向位置", value: $store.offsetY,
                               range: -200...200)
                        slider("大小", value: $store.scale,
                               range: 1...3)
                        slider("模糊", value: $store.blur,
                               range: 0...30)
                        slider("罩子浓度", value: $store.overlay,
                               range: 0...0.9)
                        Button("恢复默认背景", role: .destructive) {
                            store.reset()
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("背景图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: pickerItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item
                        .loadTransferable(type: Data.self) {
                        store.setImage(data: data)
                    }
                    pickerItem = nil
                }
            }
        }
    }

    /// 手机框比例预览：宽 220、高按 19.5:9；背景偏移/
    /// 模糊按框宽与屏宽比缩放，所见即全屏位置。
    private var preview: some View {
        let width: CGFloat = 220
        let height = width * 19.5 / 9
        let ratio = Double(width / UIScreen.main.bounds.width)
        return ZStack {
            CustomBackgroundView(previewScale: ratio)
                .frame(width: width, height: height)
            VStack(alignment: .leading, spacing: 14) {
                Text("聚合音乐")
                    .font(.title3)
                    .fontWeight(.bold)
                VStack(alignment: .leading, spacing: 2) {
                    Text("示例歌曲")
                        .font(.subheadline)
                    Text("示例歌手 · QQ音乐")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("另一首歌")
                        .font(.subheadline)
                    Text("另一位歌手 · 酷狗音乐")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .environment(
                \.colorScheme,
                store.previewTextScheme ?? .dark)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .overlay {
            RoundedRectangle(cornerRadius: 28)
                .stroke(Color.secondary.opacity(0.4), lineWidth: 1)
        }
    }

    private func slider(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        HStack {
            Text(title)
                .frame(width: 72, alignment: .leading)
            Slider(value: value, in: range)
        }
    }
}

/// v138：List 行底随背景——有自定义背景时行底半透明
/// 不遮图（安卓口径：卡片全/半透明），无图回系统
/// 默认行底。挂在 List 的每一行上。
struct ThemedRowBackground: ViewModifier {
    @ObservedObject private var store = BackgroundStore.shared

    @ViewBuilder
    func body(content: Content) -> some View {
        if store.image == nil {
            content
        } else {
            content.listRowBackground(
                Color.secondary.opacity(0.12))
        }
    }
}

extension View {
    func themedRowBackground() -> some View {
        modifier(ThemedRowBackground())
    }
}
