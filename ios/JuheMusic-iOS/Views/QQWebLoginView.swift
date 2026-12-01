import SwiftUI
import WebKit

/// v82：QQ 网页收割备用登录（移植设计 A，Mineradio 2.2.0
/// openQQMusicLoginWindow 流程）——内嵌 y.qq.com 个人主页，
/// 用户在网页里用官方自己的流程完成登录；本页只做一件事：
/// 从 WKWebView 的 httpCookieStore 里读 qq.com 域 cookie，
/// 按 LoginService 的分级口径（A.2）判级：
/// - 达播放级（qm_keyst / qqmusic_key / music_key / wxskey
///   任一）→ 交 LoginService.qqAcceptWebLoginCookies 当场
///   校验落盘，通了才关页；
/// - 只到登录级（只有 p_skey / skey 一类网页票据）→
///   warmup：只触发一次，把页面导航到网页播放器
///   （/n/ryqq/player）——qm_keyst 要等播放器页初始化时
///   才由服务端下发，不预热就永远卡在半登录；继续轮询
///   等播放级，绝不拿半登录落盘覆盖旧会话；
/// - 没登录 → 自动点页面上的「登录」钮（只试到点开为止）。
/// 不读表单、不接触用户输入的账号密码验证码——凭证只以
/// cookie 形式出现。数据存储用 WKWebsiteDataStore.default()
/// （持久化），与系统 Safari 不共享，但本 App 内多次打开
/// 可复用网页登录态（与网易 / 汽水网页登录同口径）。
struct QQWebLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = QQWebViewStore()
    @State private var hint: String?
    @State private var handedOff = false
    /// 校验在途防重入：自动轮询 1.2 秒一轮，校验是一发
    /// 网络请求，没回来之前不叠发。
    @State private var validating = false
    /// 已校验过的候选 Cookie 指纹（拼串）：自动轮询只在
    /// 收割结果变化时才再校验，同一批未认的 Cookie 不反复
    /// 打校验请求；手动按钮强制重验。
    @State private var attemptedFingerprint = ""
    /// 自动点登录只试到成功 / 已开为止：tryOpenLogin 回
    /// clicked / already 后置位停试；notfound 不置位，随
    /// 现有轮询下一拍重试。
    @State private var loginOpenAttempted = false
    /// warmup 只触发一次（Mineradio 同口径）：置位后不再
    /// 重复导航播放器页，免得把用户正在操作页面冲掉。
    @State private var warmupTriggered = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                QQWebView(store: store)
                    .ignoresSafeArea(edges: .bottom)
                Divider()
                VStack(spacing: 8) {
                    Text("这是扫码之外的备用登录：在上面的 QQ 音乐网页里完成登录，App 会自动接上账号。若只差最后一步授权，页面会自动跳到播放器页补全，你在播放器页里点一次播放 / 登录就行。登录全程在官方页面里完成，App 不会接触你输入的内容。")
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
            .navigationTitle("QQ 音乐网页登录")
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
        }
    }

    /// 读一次 cookie 存储并按级处理：
    /// 播放级 → 指纹门后交 LoginService 校验落盘，通则
    /// 关页、未通留橙字提示；登录级 → warmup 状态机；
    /// 无登录 → 手动时只留提示，自动时试着点开登录弹窗。
    private func check(manual: Bool) async {
        guard !handedOff, !validating else { return }
        let cookies = await store.readQQCookies()
        switch LoginService.qqWebGrade(of: cookies) {
        case .playback:
            let fingerprint = LoginService
                .qqWebCookieHeader(from: cookies)
            if !manual, fingerprint == attemptedFingerprint {
                return
            }
            validating = true
            attemptedFingerprint = fingerprint
            let ok = await loginService
                .qqAcceptWebLoginCookies(cookies)
            validating = false
            if ok {
                handedOff = true
                dismiss()
            } else {
                hint = "已检测到完整登录，但账号校验没通过——请确认网页里登录的是你的 QQ 账号，再点一次检测。"
            }
        case .loginOnly:
            if !warmupTriggered {
                warmupTriggered = true
                hint = "已检测到登录，正在打开播放器页补全授权…"
                Task {
                    // Mineradio 口径：发现半登录后稍等再跳，
                    // 让 profile 页的登录结果先落稳。
                    try? await Task.sleep(
                        nanoseconds: 900_000_000)
                    store.loadPlayerPage()
                }
            } else {
                hint = "还差一步：请在打开的播放器页里点一次播放/登录让授权下发，再点完成检测"
            }
        case .none:
            if manual {
                hint = "还没检测到登录凭证——请先在网页里把登录走完，再点一次。"
            } else {
                await autoOpenLoginIfNeeded()
            }
        }
    }

    /// 自动点登录——还没点开过时才试：clicked → 置位 +
    /// 留提示；already → 只置位（不扰 hint）；notfound →
    /// 不置位，下一拍再试，hint 不动防闪烁。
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

/// 持有 WKWebView 实例的小盒子：representable 负责创建，
/// 页面负责经它读 cookie / 刷新 / 跳播放器页。cookie 读取
/// 只取 qq.com 域（登录结果落在 y.qq.com / qqmusic.qq.com
/// 等子域上），其余域一律不碰。
final class QQWebViewStore: ObservableObject {
    var webView: WKWebView?

    /// JS 其一（与汽水网页登录同款）：改写 viewport——
    /// 桌面站点写死 maximum-scale=1、user-scalable=no 禁
    /// 缩放时，页面元素可能溢出屏幕点不到；改后允许捏合
    /// 缩放兜底。
    static let viewportFixJS = #"(function(){var m=document.querySelector('meta[name="viewport"]');if(!m){m=document.createElement('meta');m.setAttribute('name','viewport');document.head.appendChild(m);}m.setAttribute('content','width=device-width, initial-scale=1, minimum-scale=0.25, maximum-scale=5, user-scalable=yes');return 'ok';})()"#

    /// JS 其二：点开登录弹窗。先判已开绝不点（防把弹窗
    /// 点关）：可见的 ptlogin iframe 在场、或页面上已有
    /// 可见的「快速安全登录」字样 = 弹窗在场，回
    /// "already"；否则找文本恰为「登录」或「登陆」的
    /// 最短可见元素点击回 "clicked"；找不到回
    /// "notfound"。
    static let openLoginJS = #"""
        (function(){
          function vis(e){if(!e)return false;var r=e.getBoundingClientRect();var s=getComputedStyle(e);return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden';}
          var frames=document.querySelectorAll('iframe');
          for(var i=0;i<frames.length;i++){var src=frames[i].src||'';if(vis(frames[i])&&(src.indexOf('ptlogin')>=0||src.indexOf('open.qq')>=0)){return 'already';}}
          var all=document.querySelectorAll('div,span,a,button,input');
          for(var j=0;j<all.length;j++){var t=(all[j].innerText||all[j].value||'');if(vis(all[j])&&t.indexOf('快速安全登录')>=0){return 'already';}}
          var cand=document.querySelectorAll('a,button,div,span');
          var best=null;
          for(var k=0;k<cand.length;k++){var e=cand[k];if(!vis(e))continue;var tx=(e.innerText||'').trim();if(tx==='登录'||tx==='登陆'){if(!best||tx.length<(best.innerText||'').trim().length){best=e;}}}
          if(best){best.click();return 'clicked';}
          return 'notfound';
        })()
        """#

    func reload() {
        webView?.reload()
    }

    /// warmup：把本 webView 导航到网页播放器页——播放器
    /// 初始化时服务端才下发 qm_keyst（播放级票据）。
    func loadPlayerPage() {
        guard let url = URL(
            string: "https://y.qq.com/n/ryqq/player")
        else { return }
        webView?.load(URLRequest(url: url))
    }

    /// evaluateJavaScript 的 async 包装：取 String 结果，
    /// 出错 / 非 String 一律回 ""。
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

    func readQQCookies() async -> [String: String] {
        guard let webView else { return [:] }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [String: String] = [:]
        for cookie in all
        where cookie.domain.contains("qq.com") {
            result[cookie.name] = cookie.value
        }
        return result
    }
}

private struct QQWebView: UIViewRepresentable {
    let store: QQWebViewStore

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
        // 桌面 Safari UA：让 y.qq.com 渲染完整的桌面网页
        // 登录 UI（与网易 / 汽水网页登录同串、同口径）。
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) " +
            "Version/17.4 Safari/605.1.15"
        if let url = URL(
            string: "https://y.qq.com/n/ryqq/profile") {
            webView.load(URLRequest(url: url))
        }
        store.webView = webView
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate,
        WKUIDelegate {
        /// 页面加载完成即注入 viewport 改写（与 Store 共用
        /// 同一份 JS 常量）；失败静默，不挡页面使用。
        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(
                QQWebViewStore.viewportFixJS,
                completionHandler: nil)
        }

        /// window.open 一律拦回本 webView 加载（Mineradio
        /// 同款）：QQ 登录流程若以弹窗开 ptlogin 页，新窗
        /// 口在 WKWebView 里默认无人接管会直接丢流程。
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
