import SwiftUI
import WebKit

/// QQ 网页账号登录：在 WKWebView 里打开 QQ 登录页（xui.ptlogin2.qq.com），用户输 QQ 号密码登录；
/// 检测到跳转到 login_jump 即视为登录成功，读全部 Cookie 交给 LoginService 收会话，自动关闭。
/// 密码只在 QQ 登录页内输入，App 不读密码、不注入 JS、不截图。登录页若弹滑块验证，在页内完成即可。
struct WebLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                QQWebViewRepresentable(
                    url: LoginService.qqWebLoginURL,
                    onLoggedIn: { cookies in
                        Task {
                            await loginService.finishWebLogin(cookies: cookies)
                            dismiss()
                        }
                    }
                )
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

/// WKWebView 包装：加载 QQ 登录页；检测到跳转到 login_jump 即登录成功，读 Cookie 回调。
private struct QQWebViewRepresentable: UIViewRepresentable {
    let url: URL
    let onLoggedIn: ([String: String]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoggedIn: onLoggedIn)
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
        let onLoggedIn: ([String: String]) -> Void
        private var didFinish = false

        init(onLoggedIn: @escaping ([String: String]) -> Void) {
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
            guard !didFinish,
                  let url = navigationAction.request.url,
                  url.host == "graph.qq.com",
                  url.path == "/oauth2.0/login_jump" else { return }
            didFinish = true
            // 稍等半秒让跳转完成、Cookie 落盘，再读。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    var jar: [String: String] = [:]
                    for cookie in cookies {
                        jar[cookie.name] = cookie.value
                    }
                    self.onLoggedIn(jar)
                }
            }
        }
    }
}
