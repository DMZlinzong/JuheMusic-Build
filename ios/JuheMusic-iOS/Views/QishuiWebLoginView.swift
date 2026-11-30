import SwiftUI
import WebKit

/// v74：汽水官网页登录——内嵌汽水官方合作平台页
/// （music.douyin.com），用户在网页里用官方自己的流程
/// （验证码 / 密码 / 抖音扫码）完成登录；本页只做一件事：
/// 从 WKWebView 的 httpCookieStore 里读登录结果 cookie，
/// 发现会话键后整批交给 QishuiClient 当场验证
/// （acceptWebLoginCookies：拿候选 Cookie 真发一发原生拉，
/// 信封 err==0 才保存），验证通才关页。App 不注入任何
/// JS、不读表单、不接触用户输入的手机号/密码/验证码——
/// 凭证只以 cookie 形式出现。数据存储用
/// WKWebsiteDataStore.default()（持久化），与系统 Safari
/// 不共享，但本 App 内多次打开可复用网页登录态。
struct QishuiWebLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = QishuiWebViewStore()
    @State private var hint: String?
    @State private var handedOff = false
    /// 验证在途防重入：自动轮询 2.5 秒一轮，验证是一发
    /// 网络请求，没回来之前不叠发。
    @State private var validating = false
    /// 已验证过的候选 Cookie 指纹（拼串）：自动轮询只在
    /// 收割结果变化时才再验证，同一批未认的 Cookie 不反复
    /// 打验证请求；手动按钮强制重验。
    @State private var attemptedFingerprint = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                QishuiWebView(store: store)
                    .ignoresSafeArea(edges: .bottom)
                Divider()
                VStack(spacing: 8) {
                    Text("在上面的汽水官方页面里点右上角『登录/注册』，在官方弹窗里完成登录（验证码 / 密码 / 抖音扫码都可以，页面是官方的，App 不会接触你输入的内容）。登录成功后点下面的按钮，App 会当场验证并接上你的账号。")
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
                }
                .padding()
            }
            .navigationTitle("汽水官网登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { store.reload() }
                }
            }
            // 轻量自动检测：页面开着时每 2.5 秒看一眼 cookie，
            // 会话键一出现（且与上次验证过的不同）就自动验证，
            // 验证通自动关页，用户连按钮都不用点。
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled { return }
                    await check(manual: false)
                    if handedOff { return }
                }
            }
        }
    }

    /// 汽水会话判据键（与 QishuiClient.passportSessionKeys
    /// 同口径：任一非空即视为网页侧已登录）。
    private static let sessionKeys =
        ["sessionid", "sessionid_ss", "sid_tt", "sid_guard"]

    /// 读一次 cookie 存储：无会话键 → 手动时只留提示；
    /// 有会话键 → 交 QishuiClient 验证保存：通则关页；
    /// 未认 → 橙字提示、不关页、继续轮询等下一批 Cookie。
    private func check(manual: Bool) async {
        guard !handedOff, !validating else { return }
        let cookies = await store.readSessionCookies()
        let hasSession = Self.sessionKeys.contains {
            !(cookies[$0] ?? "").isEmpty
        }
        guard hasSession else {
            if manual {
                hint = "还没检测到登录凭证——请先在网页里把登录走完，再点一次。"
            }
            return
        }
        let fingerprint = cookies
            .map { "\($0.key)=\($0.value)" }.sorted()
            .joined(separator: "; ")
        if !manual, fingerprint == attemptedFingerprint { return }
        validating = true
        attemptedFingerprint = fingerprint
        let ok = await QishuiClient.shared
            .acceptWebLoginCookies(cookies)
        validating = false
        if ok {
            handedOff = true
            dismiss()
        } else {
            hint = "已检测到登录，但原生接口没认这份会话——可以先在网页里确认已登录，再点一次检测。"
        }
    }
}

/// 持有 WKWebView 实例的小盒子：representable 负责创建，
/// 页面负责经它读 cookie / 刷新。cookie 读取只取
/// douyin.com / qishui.com 域（合作平台与 passport 跳转
/// 落在这两系域名上），其余域一律不碰。
final class QishuiWebViewStore: ObservableObject {
    var webView: WKWebView?

    func reload() {
        webView?.reload()
    }

    func readSessionCookies() async -> [String: String] {
        guard let webView else { return [:] }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [String: String] = [:]
        for cookie in all
        where cookie.domain.contains("douyin.com")
            || cookie.domain.contains("qishui.com") {
            result[cookie.name] = cookie.value
        }
        return result
    }
}

private struct QishuiWebView: UIViewRepresentable {
    let store: QishuiWebViewStore

    func makeUIView(context: Context) -> WKWebView {
        if let existing = store.webView { return existing }
        let configuration = WKWebViewConfiguration()
        // 持久化数据存储：网页登录态在本 App 内留存（收割靠的也是它）。
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // 桌面 Safari UA：让官网渲染完整的桌面网页登录 UI
        // （与网易官网登录页同串、同口径）。
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) " +
            "Version/17.4 Safari/605.1.15"
        if let url = URL(string: "https://music.douyin.com/") {
            webView.load(URLRequest(url: url))
        }
        store.webView = webView
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
