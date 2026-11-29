import SwiftUI
import WebKit

/// v33：网易官网页登录——内嵌网易官网（music.163.com）的真实登录页，
/// 用户在网页里用官网自己的流程（扫码 / 短信等）完成登录；本页只做
/// 一件事：从 WKWebView 的 httpCookieStore 里读登录结果 cookie，
/// 发现 MUSIC_U 后整批交给 LoginService 收割校验（见
/// neteaseAcceptWebLoginCookies）。App 不注入任何 JS、不读表单、
/// 不接触用户输入的账号密码验证码——凭证只以 cookie 形式出现。
/// 数据存储用 WKWebsiteDataStore.default()（持久化），与系统
/// Safari 不共享，但本 App 内多次打开可复用网页登录态。
struct NeteaseWebLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = NeteaseWebViewStore()
    @State private var hint: String?
    @State private var handedOff = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                NeteaseWebView(store: store)
                    .ignoresSafeArea(edges: .bottom)
                Divider()
                VStack(spacing: 8) {
                    Text("在上面的网易官网页面里点「登录」完成登录（官网自己的扫码 / 验证流程）。登录成功后点下面的按钮，App 会自动接上你的账号——不需要再回扫码页扫码。")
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
                }
                .padding()
            }
            .navigationTitle("网易官网登录")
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
            // MUSIC_U 一出现就自动收割并关页，用户连按钮都不用点。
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

    /// 读一次 cookie 存储：有 MUSIC_U 就整批交给 LoginService 并关页；
    /// 手动点按钮但还没登好时，只留一句提示在页内（LoginService 侧
    /// 也会记一条「MUSIC_U 无」的路径记录）。
    private func check(manual: Bool) async {
        guard !handedOff else { return }
        let cookies = await store.read163Cookies()
        let hasMusicU = !(cookies["MUSIC_U"] ?? "").isEmpty
        if hasMusicU {
            handedOff = true
            loginService.neteaseAcceptWebLoginCookies(cookies)
            dismiss()
        } else if manual {
            loginService.neteaseAcceptWebLoginCookies(cookies)
            hint = "还没检测到登录凭证——请先在网页里把登录走完，再点一次。"
        }
    }
}

/// 持有 WKWebView 实例的小盒子：representable 负责创建，页面负责
/// 经它读 cookie / 刷新。cookie 读取只取 163.com 域（官网登录结果
/// 落在 music.163.com 及其父域上），其余域一律不碰。
final class NeteaseWebViewStore: ObservableObject {
    var webView: WKWebView?

    func reload() {
        webView?.reload()
    }

    func read163Cookies() async -> [String: String] {
        guard let webView else { return [:] }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [String: String] = [:]
        for cookie in all where cookie.domain.contains("163.com") {
            result[cookie.name] = cookie.value
        }
        return result
    }
}

private struct NeteaseWebView: UIViewRepresentable {
    let store: NeteaseWebViewStore

    func makeUIView(context: Context) -> WKWebView {
        if let existing = store.webView { return existing }
        let configuration = WKWebViewConfiguration()
        // 持久化数据存储：网页登录态在本 App 内留存（收割靠的也是它）。
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // 桌面 Safari UA：让官网渲染完整的桌面网页登录 UI
        // （移动版页面会把登录往 App 里引，桌面版才是完整网页流）。
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) " +
            "Version/17.4 Safari/605.1.15"
        if let url = URL(string: "https://music.163.com/") {
            webView.load(URLRequest(url: url))
        }
        store.webView = webView
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
