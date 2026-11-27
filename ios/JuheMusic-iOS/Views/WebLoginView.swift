import SwiftUI
import WebKit

/// QQ 网页账号登录：在 WKWebView 里打开 QQ 登录页（xui.ptlogin2.qq.com），用户输 QQ 号密码登录。
/// 成功检测以 Cookie 为准：每次页面加载完成都查 WKWebView 的 Cookie，一旦出现 `uin` +
/// `skey`/`p_skey` 即视为登录成功（不再只认 login_jump 跳转，因为 xlogin 成功后不一定恰好
/// 走到该地址，中途还可能弹滑块/扫码二次验证）。读 Cookie 带多次重试（0.5 秒起，最多 3 秒），
/// 防止 Cookie 还没落盘就读到空罐子。密码只在 QQ 登录页内输入，App 不读密码、不注入 JS、不截图。
/// 登录页若弹滑块验证，在页内完成即可；若弹扫码验证，用另一台设备的 QQ 扫一下即可。
struct WebLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @State private var statusText = "正在打开 QQ 登录页…"

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                QQWebViewRepresentable(
                    url: LoginService.qqWebLoginURL,
                    onStatus: { text in statusText = text },
                    onLoggedIn: { cookies in
                        Task {
                            await loginService.finishWebLogin(cookies: cookies)
                            dismiss()
                        }
                    }
                )
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .padding(.top, 8)
                Text("在 QQ 登录页输入 QQ 号和密码（只在 QQ 页面内使用，App 不读取密码）；登录成功后自动关闭。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
            .navigationTitle("QQ 账号登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

/// WKWebView 包装：加载 QQ 登录页；检测到登录成功（Cookie 里出现 uin + skey/p_skey）后读全部
/// Cookie 交给 LoginService 收会话，自动关闭。
private struct QQWebViewRepresentable: UIViewRepresentable {
    let url: URL
    let onStatus: (String) -> Void
    let onLoggedIn: ([String: String]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onStatus: onStatus, onLoggedIn: onLoggedIn)
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onStatus: (String) -> Void
        let onLoggedIn: ([String: String]) -> Void
        private var didFinish = false

        init(onStatus: @escaping (String) -> Void,
             onLoggedIn: @escaping ([String: String]) -> Void) {
            self.onStatus = onStatus
            self.onLoggedIn = onLoggedIn
        }

        /// QQ 互联登录会用 window.open 弹新窗口；WKWebView 默认不支持多窗口会把请求丢掉，
        /// 这里把弹窗 URL 直接在同一个 WebView 里打开，登录流程不断。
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

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(.allow)
            guard !didFinish else { return }
            // 每次导航都查一次 Cookie：成功跳转到 login_jump 时 Cookie 应该已就位；
            // 若还没落盘，checkCookies 会自己重试。
            checkCookies(webView: webView, attemptsLeft: 6)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !didFinish else { return }
            checkCookies(webView: webView, attemptsLeft: 6)
        }

        /// 读 WKWebView 的全部 Cookie：出现 uin + skey/p_skey 即登录成功。
        /// 读不到就每 0.5 秒重试一次（最多 6 次 ≈ 3 秒），防止 Cookie 还没落盘。
        private func checkCookies(webView: WKWebView, attemptsLeft: Int) {
            guard !didFinish else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.didFinish else { return }
                var jar: [String: String] = [:]
                for cookie in cookies {
                    jar[cookie.name] = cookie.value
                }
                if let uin = jar["uin"], !uin.isEmpty,
                   jar["skey"] != nil || jar["p_skey"] != nil {
                    self.didFinish = true
                    self.onStatus("已检测到登录成功，正在保存会话…")
                    self.onLoggedIn(jar)
                    return
                }
                if attemptsLeft > 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.checkCookies(webView: webView, attemptsLeft: attemptsLeft - 1)
                    }
                }
            }
        }
    }
}
