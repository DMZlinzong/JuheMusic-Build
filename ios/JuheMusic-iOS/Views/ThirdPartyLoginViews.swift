import SwiftUI
import WebKit

/// v147：酷狗概念版短信登录（lite 身份，独立 token；
/// 登录后每日自动领免费 VIP）与咪咕官方页登录
/// （passport.migu.cn 官方页，短 token 换 pacmtoken，
/// App 不接触账号密码）。

struct KugouLiteLoginView: View {
    @ObservedObject var loginService: LoginService
    @State private var mobile = ""
    @State private var code = ""
    @State private var countdown = 0
    @State private var sending = false
    @State private var loggingIn = false
    @State private var message: String?

    var body: some View {
        VStack(spacing: 16) {
            Text("酷狗概念版登录")
                .font(.headline)
            Text("手机号短信验证码登录。概念版每日自动领免费 VIP，登录态只存本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            TextField("手机号", text: $mobile)
                .keyboardType(.phonePad)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 10) {
                TextField("验证码", text: $code)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                Button(countdown > 0 ? "\(countdown)s" : "发送验证码") {
                    Task { await sendCode() }
                }
                .buttonStyle(.bordered)
                .disabled(
                    sending || countdown > 0 || mobile.count != 11)
            }
            Button(loggingIn ? "登录中…" : "登录") {
                Task { await login() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                loggingIn || mobile.count != 11 || code.isEmpty)
            if mobile.count != 11 {
                Text("先填 11 位手机号")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if code.isEmpty {
                Text("填验证码后点登录")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding()
        .onAppear {
            mobile = UserDefaults.standard
                .string(forKey: "juhe.kgl.mobile") ?? ""
        }
    }

    private func sendCode() async {
        sending = true
        defer { sending = false }
        UserDefaults.standard.set(mobile, forKey: "juhe.kgl.mobile")
        do {
            try await KugouLiteClient.shared
                .sendMobileCode(mobile: mobile)
            message = "验证码已发送"
            countdown = 60
            Task {
                while countdown > 0 {
                    try? await Task.sleep(
                        nanoseconds: 1_000_000_000)
                    countdown -= 1
                }
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func login() async {
        loggingIn = true
        defer { loggingIn = false }
        do {
            _ = try await KugouLiteClient.shared
                .loginByVerifyCode(mobile: mobile, code: code)
            await KugouLiteClient.shared.claimDailyVIP()
            loginService.thirdPartyAcceptLoginSuccess(source: .kugouLite)
        } catch {
            message = error.localizedDescription
        }
    }
}

struct MiguLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = MiguWebViewStore()
    @State private var hint: String?
    @State private var handedOff = false

    var body: some View {
        VStack(spacing: 0) {
            MiguWebView(store: store)
                .ignoresSafeArea(edges: .bottom)
            Divider()
            VStack(spacing: 8) {
                Text("在上面的咪咕官方页面里完成登录，登录成功后 App 自动接上账号。")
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
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if Task.isCancelled { return }
                await check(manual: false)
                if handedOff { return }
            }
        }
    }

    private func check(manual: Bool) async {
        guard !handedOff else { return }
        // 路径一：重定向 URL 带短 token。
        if let token = store.shortToken, !token.isEmpty {
            handedOff = true
            do {
                _ = try await MiguClient.shared
                    .exchangeShortToken(token)
                loginService.thirdPartyAcceptLoginSuccess(
                    source: .migu)
                dismiss()
            } catch {
                handedOff = false
                hint = error.localizedDescription
            }
            return
        }
        // 路径二：cookie 里已有 pacmtoken 直接收割。
        let cookies = await store.readMiguCookies()
        if let pacm = cookies["pacmtoken"], !pacm.isEmpty {
            handedOff = true
            var session = MusicSession(
                source: .migu, accountID: "migu", server: nil,
                provider: nil, revision: 1, credential: pacm,
                expiresAt: nil)
            session.displayName = "咪咕用户"
            SessionStore.shared.save(session)
            MiguClient.shared.clearExpiredFlag()
            MiguClient.shared.noteLoginProbe("login ok via cookie")
            loginService.thirdPartyAcceptLoginSuccess(source: .migu)
            dismiss()
            return
        }
        if manual {
            hint = "还没检测到登录凭证——请先在网页里把登录走完，再点一次。"
        }
    }
}

final class MiguWebViewStore: ObservableObject {
    var webView: WKWebView?
    var shortToken: String?

    func readMiguCookies() async -> [String: String] {
        guard let webView else { return [:] }
        let store = webView.configuration.websiteDataStore
            .httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation {
            continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [String: String] = [:]
        for cookie in all where cookie.domain.contains("migu.cn") {
            result[cookie.name] = cookie.value
        }
        return result
    }
}

private struct MiguWebView: UIViewRepresentable {
    let store: MiguWebViewStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = store.webView { return existing }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(
            frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/17.0 Mobile/15E148 Safari/604.1"
        if let url = URL(
            string: "https://passport.migu.cn/login"
                + "?sourceid=204040&apptype=2&forceAuthn=true"
                + "&isPassive=false&display=wap&relayState="
                + "&logintype=3") {
            webView.load(URLRequest(url: url))
        }
        store.webView = webView
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let store: MiguWebViewStore
        init(store: MiguWebViewStore) { self.store = store }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url,
               let components = URLComponents(
                   url: url, resolvingAgainstBaseURL: false),
               let items = components.queryItems {
                for name in ["token", "utoken", "miguToken", "ptoken"] {
                    if let value = items.first(
                        where: { $0.name == name })?.value,
                       !value.isEmpty {
                        store.shortToken = value
                    }
                }
            }
            decisionHandler(.allow)
        }
    }
}
