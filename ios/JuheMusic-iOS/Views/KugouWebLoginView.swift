import SwiftUI
import WebKit

/// v83：酷狗官网登录页收割（一期，移植设计 B.1.1，Mineradio
/// 2.2.0 openKugouMusicLoginWindow 流程）——内嵌
/// www.kugou.com 官网，用户在网页里用官方自己的流程完成
/// 登录；本页只做一件事：从 WKWebView 的 httpCookieStore
/// 里读 kugou.com 域 cookie，按 KugouClient.extractKugouAuth
/// 的分级口径判级：
/// - 达播放级（userid 有效且 token 非空）→ 交
///   LoginService.kugouAcceptWebLoginCookies 当场落盘，
///   通了才关页；
/// - 只到登录级（有 userid 无 token）→ warmup：只触发一次，
///   把页面导航到用户中心编辑页（/newuc/user/uc/type=edit）
///   ——该页会逼服务端把 token 等播放凭证下发齐；继续轮询
///   等播放级；
/// - 半登录收尾（与 QQ 的故意分歧，设计 B.2）：仅登录级时
///   用户点「完成登录 / 检测」或关页，按 Mineradio 口径
///   接受半登录落盘（移动/Web 两路取址不依赖 token，半登
///   录仍可搜可播免费歌；收藏同步才需要完整登录）；
/// - 没登录 → 自动点页面上的「登录」钮（只试到点开为止）。
/// 不读表单、不接触用户输入的账号密码验证码——凭证只以
/// cookie 形式出现。数据存储用 WKWebsiteDataStore.default()
/// （持久化），本 App 内多次打开可复用网页登录态（与网易 /
/// QQ / 汽水网页登录同口径）。
struct KugouWebLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = KugouWebViewStore()
    @State private var hint: String?
    @State private var handedOff = false
    /// 校验/落盘在途防重入（自动轮询 1.2 秒一轮，不叠发）。
    @State private var validating = false
    /// 已落盘过的候选 Cookie 指纹（拼串）：自动轮询只在
    /// 收割结果变化时才再提交，同一批不反复落盘；手动
    /// 按钮强制重验。
    @State private var attemptedFingerprint = ""
    /// 自动点登录只试到成功 / 已开为止（同 QQ 版口径）。
    @State private var loginOpenAttempted = false
    /// warmup 只触发一次（Mineradio 同口径）。
    @State private var warmupTriggered = false
    /// 最近一次收割的原始 cookie 与分级（关页时若停在
    /// 半登录，按 Mineradio 口径补一发半登录落盘）。
    @State private var lastHarvested: [String: String] = [:]
    @State private var lastGradeLoginOnly = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                KugouWebView(store: store)
                    .ignoresSafeArea(edges: .bottom)
                Divider()
                VStack(spacing: 8) {
                    Text("在上面的酷狗官网里完成登录，App 会自动接上账号。若只差播放授权，页面会自动跳到用户中心补全。半登录（没拿到播放授权）也能先保存：可以搜索、播放免费歌曲，收藏同步需要完整登录。登录全程在官方页面里完成，App 不会接触你输入的内容。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if let hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    }
                    Button("完成登录 / 检测") {
                        Task { await check(manual: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(validating)
                    Button("打开登录弹窗") {
                        Task { await manualOpenLogin() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
            .navigationTitle("酷狗音乐网页登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { store.reload() }
                }
            }
            // 自动检测：页面开着时每 1.2 秒看一眼 cookie
            // （对齐 Mineradio 轮询节拍），分级处理见 check。
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if Task.isCancelled { return }
                    await check(manual: false)
                    if handedOff { return }
                }
            }
            // 关页收尾：停在半登录时按 Mineradio 口径补一发
            // 半登录落盘（完整级在 check 里已落盘并关页，
            // handedOff 时不重复）。
            .onDisappear {
                guard !handedOff, lastGradeLoginOnly,
                      !lastHarvested.isEmpty else { return }
                let harvested = lastHarvested
                Task {
                    _ = await loginService
                        .kugouAcceptWebLoginCookies(harvested)
                }
            }
        }
    }

    /// 读一次 cookie 存储并按级处理：播放级 → 指纹门后交
    /// LoginService 落盘，通则关页；登录级 → warmup 状态
    /// 机（手动点完成则直接按半登录落盘）；无登录 → 手动
    /// 时只留提示，自动时试着点开登录弹窗。
    private func check(manual: Bool) async {
        guard !handedOff, !validating else { return }
        let cookies = await store.readKugouCookies()
        lastHarvested = cookies
        let header = KugouClient.cookieHeader(from: cookies)
        let auth = KugouClient.extractAuth(cookieHeader: header)
        lastGradeLoginOnly = auth.loggedIn && !auth.playbackReady
        if auth.playbackReady {
            if !manual, header == attemptedFingerprint { return }
            validating = true
            attemptedFingerprint = header
            let ok = await loginService
                .kugouAcceptWebLoginCookies(cookies)
            validating = false
            if ok {
                handedOff = true
                dismiss()
            } else {
                hint = "已检测到完整登录，但保存没成功——请再点一次检测。"
            }
        } else if auth.loggedIn {
            if manual {
                // 半登录手动收尾：按 Mineradio 口径落盘
                // （可搜可播免费歌，收藏同步需完整登录）。
                validating = true
                let ok = await loginService
                    .kugouAcceptWebLoginCookies(cookies)
                validating = false
                if ok {
                    handedOff = true
                    dismiss()
                } else {
                    hint = "半登录保存没成功——请再点一次检测。"
                }
                return
            }
            if !warmupTriggered {
                warmupTriggered = true
                hint = "已检测到登录，正在打开用户中心补全播放授权…"
                Task {
                    // Mineradio 口径：发现半登录后稍等再跳，
                    // 让官网的登录结果先落稳。
                    try? await Task.sleep(
                        nanoseconds: 900_000_000)
                    store.loadWarmupPage()
                }
            } else {
                hint = "已登录，还差播放授权：可以继续在用户中心页操作等授权下发，或点『完成登录 / 检测』先按半登录保存（收藏同步需完整登录）。"
            }
        } else {
            if manual {
                hint = "还没检测到登录凭证——请先在网页里把登录走完，再点一次。"
            } else {
                await autoOpenLoginIfNeeded()
            }
        }
    }

    /// 自动点登录——还没点开过时才试（同 QQ 版口径）。
    private func autoOpenLoginIfNeeded() async {
        guard !handedOff, !loginOpenAttempted else { return }
        let r = await store.tryOpenLogin()
        switch r {
        case "clicked":
            loginOpenAttempted = true
            hint = "已帮你点开登录弹窗，在弹窗里完成登录就行。"
        case "already":
            loginOpenAttempted = true
        default:
            break
        }
    }

    /// 手动「打开登录弹窗」——三种结果都给一句提示。
    private func manualOpenLogin() async {
        let r = await store.tryOpenLogin()
        switch r {
        case "clicked":
            loginOpenAttempted = true
            hint = "已帮你点开登录弹窗，在弹窗里完成登录就行。"
        case "already":
            loginOpenAttempted = true
            hint = "登录弹窗已经开着啦，在弹窗里登录就行。"
        default:
            hint = "没找到登录按钮——双指捏合把页面缩小一点，点页面上的『登录』。"
        }
    }
}

/// 持有 WKWebView 实例的小盒子（同 QQ 版结构）：页面负责
/// 经它读 cookie / 刷新 / 跳预热页。cookie 读取只取
/// kugou.com 域，其余域一律不碰。
final class KugouWebViewStore: ObservableObject {
    var webView: WKWebView?

    /// viewport 改写 JS（与 QQ / 汽水网页登录同款常量）。
    static let viewportFixJS = QQWebViewStore.viewportFixJS

    /// 点开登录弹窗 JS（与 QQ 版同款：先判已开绝不点，
    /// 再找文本恰为「登录」或「登陆」的最短可见元素）。
    static let openLoginJS = QQWebViewStore.openLoginJS

    func reload() {
        webView?.reload()
    }

    /// warmup：把本 webView 导航到用户中心编辑页——该页
    /// 会逼服务端把 token 等播放凭证下发齐。
    func loadWarmupPage() {
        guard let url = URL(
            string: "https://www.kugou.com/newuc/user/uc/type=edit")
        else { return }
        webView?.load(URLRequest(url: url))
    }

    func evaluateJS(_ js: String) async -> String {
        guard let webView else { return "" }
        let value: Any? = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { result, _ in
                continuation.resume(returning: result)
            }
        }
        return (value as? String) ?? ""
    }

    /// 试着点开登录弹窗，回 "clicked" / "already" /
    /// "notfound"（失败与空结果按 "notfound" 处理）。
    func tryOpenLogin() async -> String {
        let r = await evaluateJS(Self.openLoginJS)
        return r.isEmpty ? "notfound" : r
    }

    func readKugouCookies() async -> [String: String] {
        guard let webView else { return [:] }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [String: String] = [:]
        for cookie in all
        where cookie.domain.contains("kugou.com") {
            result[cookie.name] = cookie.value
        }
        return result
    }
}

private struct KugouWebView: UIViewRepresentable {
    let store: KugouWebViewStore

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = store.webView {
            existing.navigationDelegate = context.coordinator
            existing.uiDelegate = context.coordinator
            return existing
        }
        let configuration = WKWebViewConfiguration()
        // 持久化数据存储：网页登录态在本 App 内留存（收割靠的也是它）。
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        // 桌面 Safari UA：让 kugou.com 渲染完整的桌面网页
        // 登录 UI（与网易 / QQ 网页登录同串、同口径）。
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) " +
            "Version/17.4 Safari/605.1.15"
        if let url = URL(string: "https://www.kugou.com/") {
            webView.load(URLRequest(url: url))
        }
        store.webView = webView
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate,
        WKUIDelegate {
        /// 页面加载完成即注入 viewport 改写；失败静默。
        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(
                KugouWebViewStore.viewportFixJS,
                completionHandler: nil)
        }

        /// window.open 一律拦回本 webView 加载（Mineradio
        /// 同款）：登录流程若以弹窗开新页，新窗口在
        /// WKWebView 里默认无人接管会直接丢流程。
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
