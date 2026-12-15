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

/// v150：咪咕登录转圈修复。真机 v148 实证：官方页壳能到
/// （页内自带「加载中...」转圈）、JS 初始化不完成，白屏无限转；
/// 匿名 search/play 正常，排除咪咕域名整体不可达。离线抓取
/// 同一 URL 能渲染短信/密码/SIM 页，URL 本身不是死链。
/// 嫌疑（假设级，探针定案）：①apptype=2/logintype=3 触发
/// 等原生桥（SIM 一键登录）初始化；②relayState 空；
/// ③无 Referer；④window.open 无 uiDelegate 被吞。
/// 修法一次带全：去嫌疑参数+补 relayState/Referer 为线路 1，
/// sourceid 对齐 token-validate 的 220029 为线路 2，
/// music.migu.cn 桌面 UA 为线路 3；每线路 15 秒就绪超时
/// 自动换下一条，全败给明确错误+重试，永不无限转。
///
/// 真值表（phase × 事件 → 结果，边界含最后一行）：
/// loading + JS 就绪（有输入框/登录字样） → loaded，停计时
/// loading + didFinish 但 JS 未就绪（v148 转圈）→ 继续等到超时
/// loading + 15s 超时 + 非末线路 → 下一线路 loading
/// loading + 15s 超时 + 末线路 → failed（超时文案+重试）
/// loading + 导航失败 code≠-999 + 非末线路 → 下一线路
/// loading + 导航失败 + 末线路 → failed（带 code+重试）
/// 任意 + 导航失败 code=-999（主动取消/换线路）→ 忽略
/// loaded + 导航失败 → failed（重试只重载本线路，不丢已填）
/// 短 token 与上次换取失败的相同 → 不再重复换取（防 2.5s 轮询打爆）
/// cookie 含 pacmtoken（名大小写不敏感）→ 收割一次，handedOff 闩住
struct MiguLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = MiguWebViewStore()
    @State private var hint: String?
    @State private var handedOff = false
    @State private var checking = false
    @State private var failedToken = ""

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                MiguWebView(store: store)
                    .ignoresSafeArea(edges: .bottom)
                if store.phase == .loading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在打开咪咕官方登录页…"
                             + "（线路 \(store.routeIndex + 1)"
                             + "/\(MiguWebViewStore.routes.count)）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 12))
                }
                if case .failed(let message) = store.phase {
                    VStack(spacing: 12) {
                        Text("咪咕登录页没打开")
                            .font(.headline)
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        HStack(spacing: 10) {
                            Button("重新加载") { store.retry() }
                                .buttonStyle(.borderedProminent)
                            Button("换一条线路") {
                                store.nextRoute(manual: true)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding()
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 24)
                }
            }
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
                HStack(spacing: 10) {
                    Button("完成登录 / 检测") {
                        Task { await check(manual: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("重新加载") { store.retry() }
                        .buttonStyle(.bordered)
                }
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
        guard !handedOff, !checking else { return }
        checking = true
        defer { checking = false }
        // 路径一：重定向 URL 带短 token（失败过的同一枚不再重试）。
        if let token = store.shortToken, !token.isEmpty,
           token != failedToken {
            handedOff = true
            do {
                _ = try await MiguClient.shared
                    .exchangeShortToken(token)
                loginService.thirdPartyAcceptLoginSuccess(
                    source: .migu)
                dismiss()
            } catch {
                handedOff = false
                failedToken = token
                hint = error.localizedDescription
                    + "（可点重新加载再登一次）"
            }
            return
        }
        // 路径二：cookie 里已有 pacmtoken 直接收割（名不敏感大小写）。
        let cookies = await store.readMiguCookies()
        if manual {
            MiguClient.shared.noteLoginProbe(
                "check cookies=["
                + cookies.keys.sorted().joined(separator: ",")
                + "]")
        }
        let pacm = cookies.first {
            $0.key.lowercased() == "pacmtoken"
        }?.value ?? ""
        if !pacm.isEmpty {
            handedOff = true
            var session = MusicSession(
                source: .migu, accountID: "migu", server: nil,
                provider: nil, revision: 1, credential: pacm,
                expiresAt: nil)
            session.displayName = "咪咕用户"
            SessionStore.shared.save(session)
            MiguClient.shared.clearExpiredFlag()
            MiguClient.shared.noteLoginProbe(
                "login ok via cookie names=["
                + cookies.keys.sorted().joined(separator: ",")
                + "]")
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
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    struct Route {
        let url: String
        let desktopUA: Bool
        let referer: String?
    }

    /// 线路 1：原 sourceid 去嫌疑参数（apptype/logintype）
    /// + relayState 指回音乐站 + Referer。
    /// 线路 2：sourceid 对齐 token-validate 的 220029。
    /// 线路 3：音乐站本体（桌面 UA，点站内登录，cookie 收割）。
    static let routes: [Route] = [
        Route(
            url: "https://passport.migu.cn/login"
                + "?sourceid=204040&forceAuthn=true"
                + "&isPassive=false&display=wap"
                + "&relayState=https%3A%2F%2Fmusic.migu.cn%2F",
            desktopUA: false,
            referer: "https://music.migu.cn/"),
        Route(
            url: "https://passport.migu.cn/login"
                + "?sourceid=220029&forceAuthn=true"
                + "&isPassive=false&display=wap"
                + "&relayState=https%3A%2F%2Fmusic.migu.cn%2F",
            desktopUA: false,
            referer: "https://music.migu.cn/"),
        Route(
            url: "https://music.migu.cn/",
            desktopUA: true, referer: nil),
    ]

    @Published var phase: Phase = .loading
    @Published var routeIndex = 0
    var webView: WKWebView?
    var shortToken: String?
    private var generation = 0
    private var timeoutWork: DispatchWorkItem?
    private var readyWork: DispatchWorkItem?

    func begin() {
        load(route: 0)
    }

    func retry() {
        load(route: routeIndex)
    }

    func nextRoute(manual: Bool) {
        let next = routeIndex + 1
        if next < Self.routes.count {
            load(route: next)
        } else if manual {
            load(route: 0)
        }
    }

    private func load(route index: Int) {
        guard let webView, let url = URL(
            string: Self.routes[index].url) else { return }
        generation += 1
        let gen = generation
        routeIndex = index
        phase = .loading
        webView.customUserAgent = Self.routes[index].desktopUA
            ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.4 Safari/605.1.15"
            : "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.0 Mobile/15E148 Safari/604.1"
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if let referer = Self.routes[index].referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        MiguClient.shared.noteLoginProbe(
            "route=\(index + 1) start host=\(url.host ?? "?")")
        webView.load(request)
        scheduleTimeout(generation: gen)
        scheduleReadyPoll(generation: gen)
    }

    private func scheduleTimeout(generation gen: Int) {
        timeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen,
                  self.phase == .loading else { return }
            MiguClient.shared.noteLoginProbe(
                "route=\(self.routeIndex + 1) timeout15s")
            if self.routeIndex + 1 < Self.routes.count {
                self.load(route: self.routeIndex + 1)
            } else {
                self.phase = .failed(
                    "三条线路 15 秒内都没打开（网络或咪咕页面"
                    + "拦截）。检查网络后点重新加载，"
                    + "或换一条线路再试。")
            }
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 15, execute: work)
    }

    /// didFinish 只证明壳到了（v148 转圈正是壳到 JS 卡），
    /// 就绪以 JS 探针为准：有输入框或登录字样。
    private func scheduleReadyPoll(generation gen: Int) {
        readyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen,
                  self.phase == .loading,
                  let webView = self.webView else { return }
            let script = """
            (function(){var t=document.body?document.body.innerText:'';\
            var i=document.querySelectorAll('input').length;\
            var sms=t.indexOf('短信登录')>=0?1:0;\
            var pwd=t.indexOf('密码登录')>=0?1:0;\
            var login=t.indexOf('登录')>=0?1:0;\
            return document.readyState+'|'+i+'|'+sms+'|'+pwd\
            +'|'+login+'|'+t.length;})()
            """
            webView.evaluateJavaScript(script) { [weak self] value, _ in
                guard let self, self.generation == gen,
                      self.phase == .loading else { return }
                let text = (value as? String) ?? ""
                let parts = text.split(separator: "|")
                    .map(String.init)
                let inputs = parts.count > 1
                    ? (Int(parts[1]) ?? 0) : 0
                let sms = parts.count > 2 && parts[2] == "1"
                let pwd = parts.count > 3 && parts[3] == "1"
                let login = parts.count > 4 && parts[4] == "1"
                let textLen = parts.count > 5
                    ? (Int(parts[5]) ?? 0) : 0
                let ready = self.routeIndex < 2
                    ? (inputs > 0 || sms || pwd)
                    : (login && textLen > 50)
                if ready {
                    self.phase = .loaded
                    self.timeoutWork?.cancel()
                    MiguClient.shared.noteLoginProbe(
                        "route=\(self.routeIndex + 1) ready "
                        + "inputs=\(inputs) sms=\(sms ? 1 : 0) "
                        + "pwd=\(pwd ? 1 : 0) len=\(textLen)")
                    Task { await self.probeCookieNames() }
                } else {
                    self.scheduleReadyPoll(generation: gen)
                }
            }
        }
        readyWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1, execute: work)
    }

    func probeCookieNames() async {
        let cookies = await readMiguCookies()
        MiguClient.shared.noteLoginProbe(
            "cookies=["
            + cookies.keys.sorted().joined(separator: ",") + "]")
    }

    func navigationFailed(code: Int, domain: String) {
        // -999 = 主动取消（换线路/重载），不算失败。
        guard code != NSURLErrorCancelled else { return }
        MiguClient.shared.noteLoginProbe(
            "route=\(routeIndex + 1) fail code=\(code) "
            + "domain=\(domain) phase="
            + "\(phase == .loaded ? "loaded" : "loading")")
        if phase == .loading,
           routeIndex + 1 < Self.routes.count {
            load(route: routeIndex + 1)
        } else {
            timeoutWork?.cancel()
            phase = .failed(
                "咪咕登录页加载失败（错误码 \(code)）。"
                + "检查网络后点重新加载，或换一条线路再试。")
        }
    }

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
        configuration.preferences.javaScriptCanOpenWindowsAutomatically
            = true
        configuration.defaultWebpagePreferences
            .allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true
        let webView = WKWebView(
            frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        store.webView = webView
        store.begin()
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate,
        WKUIDelegate {
        let store: MiguWebViewStore
        init(store: MiguWebViewStore) { self.store = store }

        /// 只记 host/path/参数名，参数值（可能含 token）永不进探针。
        private func describe(_ url: URL) -> String {
            let names = URLComponents(
                url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.map(\.name).joined(separator: ",")
                ?? ""
            return "\(url.host ?? "?")\(url.path)"
                + (names.isEmpty ? "" : "?[\(names)]")
        }

        private func captureToken(from url: URL) {
            var pairs: [(String, String)] = []
            if let items = URLComponents(
                url: url, resolvingAgainstBaseURL: false)?
                .queryItems {
                pairs += items.map { ($0.name, $0.value ?? "") }
            }
            if let fragment = url.fragment, fragment.contains("=") {
                for part in fragment.split(separator: "&") {
                    let kv = part.split(
                        separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        pairs.append(
                            (String(kv[0]), String(kv[1])))
                    }
                }
            }
            for name in ["token", "utoken", "miguToken", "ptoken"] {
                if let value = pairs.first(
                    where: { $0.0 == name })?.1, !value.isEmpty {
                    store.shortToken = value
                    MiguClient.shared.noteLoginProbe(
                        "shortToken param=\(name) len=\(value.count)")
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy)
                -> Void
        ) {
            if let url = navigationAction.request.url {
                captureToken(from: url)
                if navigationAction.targetFrame == nil {
                    // window.open/_blank：同窗打开，不吞。
                    MiguClient.shared.noteLoginProbe(
                        "nav newwindow \(describe(url))")
                    webView.load(navigationAction.request)
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            didStartProvisionalNavigation navigation: WKNavigation!
        ) {
            if let url = webView.url {
                MiguClient.shared.noteLoginProbe(
                    "nav start \(describe(url))")
            }
        }

        func webView(
            _ webView: WKWebView,
            didFinish navigation: WKNavigation!
        ) {
            if let url = webView.url {
                captureToken(from: url)
                MiguClient.shared.noteLoginProbe(
                    "nav finish \(describe(url))")
            }
            Task { await store.probeCookieNames() }
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            let nsError = error as NSError
            store.navigationFailed(
                code: nsError.code, domain: nsError.domain)
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            let nsError = error as NSError
            store.navigationFailed(
                code: nsError.code, domain: nsError.domain)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                captureToken(from: url)
                MiguClient.shared.noteLoginProbe(
                    "nav popup \(describe(url))")
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
