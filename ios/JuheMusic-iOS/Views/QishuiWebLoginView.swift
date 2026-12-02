import SwiftUI
import WebKit

/// v77：汽水网页登录——内嵌汽水官网（music.douyin.com；
/// v111 曾试换 www.qishui.com，设备实证只有 App 下载页
/// 无登录，v112 改回，见 V112-NOTES），
/// 用户在网页里用官方自己的流程
/// （验证码 / 密码 / 抖音扫码）完成登录；本页只做一件事：
/// 从 WKWebView 的 httpCookieStore 里读登录结果 cookie，
/// 发现会话键后整批交给 QishuiClient 当场验证
/// （acceptWebLoginCookies：拿候选 Cookie 真发一发原生拉，
/// 信封 err==0 才保存），验证通才关页。v75 起注入两段
/// 辅助 JS（改写 viewport 允许缩放、自动点开登录弹窗）；
/// v76 起登录弹窗开着时用 WKWebView.pageZoom 把整页缩
/// 放到刚好装下（竖屏 1000px 定宽弹窗的永久修法）。
/// 但不读表单、不接触用户输入的手机号/密码/验证码——
/// 凭证只以 cookie 形式出现。数据存储用
/// WKWebsiteDataStore.default()（持久化），与系统 Safari
/// 不共享，但本 App 内多次打开可复用网页登录态。
struct QishuiWebLoginView: View {
    /// v110：整罐收割模式（扫码页「网页登录（备用）」
    /// 入口专用，见 V110-NOTES）——check() 的收割与
    /// accept 验证照常跑，但绝不置 handedOff、绝不
    /// dismiss；收割一轮后只留提示让用户手动关页。
    /// 默认 false = 设置页既有入口行为逐字不变。
    var harvestMode = false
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
    /// v75：自动点开登录弹窗只试到成功/已开为止：
    /// tryOpenLogin 回 clicked/already 后置位停试；
    /// notfound 不置位，随现有 2.5 秒轮询下一拍重试。
    @State private var loginOpenAttempted = false
    /// v84：fit 每拍诊断小字（fitZoom 回带：量没量到
    /// 弹窗卡、dlgW/dlgL、pageZoom 读回、目标值、应用
    /// 还是被差门跳过）。单开一行不占 hint——fit 2.5
    /// 秒一拍，共用会把登录提示冲掉。
    @State private var fitDebug: String?
    /// v88：验证诊断小字（逐发记录 + 普查一行）——从
    /// 落盘记录读回渲染，离页重进仍在；进入页面与每次
    /// 检测后刷新（refreshDiag）。v90 起逐发在前（最新
    /// 在最上）、普查压缩后殿后。
    @State private var diagLines: [String] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                QishuiWebView(store: store)
                    .ignoresSafeArea(edges: .bottom)
                Divider()
                VStack(spacing: 8) {
                    Text("页面打开后会自动帮你点开登录框；没弹出来就点『打开登录弹窗』，也可以双指捏合缩小页面，点右上角『登录/注册』。登录（验证码 / 扫码）都在汽水官方弹窗里完成，App 不会接触你输入的内容。登录成功后点『完成登录 / 检测』，App 会当场验证并接上你的汽水账号。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if let hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    }
                    if let fitDebug {
                        Text(fitDebug)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if !diagLines.isEmpty {
                        ScrollView {
                            Text(diagLines.joined(separator: "\n"))
                                .font(.system(.caption2,
                                              design: .monospaced))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                        }
                        .frame(maxHeight: 132)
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
                // v88：进页先把上轮落盘的诊断读回来（离页
                // 重进不丢证据）。
                refreshDiag()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled { return }
                    await check(manual: false)
                    // v76：同一拍贴合——弹窗开着缩到装下。
                    // v84 追加修正：弹窗不在时 fit 不再复位
                    // （漏检拍会跟用户捏住的缩放打架），复位
                    // 只走离页 resetZoom；放 handedOff 判断
                    // 之前，让关页这拍的诊断也留得下。
                    fitDebug = await store.fitZoom()
                    refreshDiag()
                    if handedOff { return }
                    await autoOpenLoginIfNeeded()
                }
            }
            // v90：fit 快拍——弹窗还没贴合好（fitConverged
            // 未立）之前 1 秒一拍催合，合上即停；主循环的
            // 2.5 秒拍不变（cookie 检测节拍不动），其 fit
            // 继续跟进弹窗关闭后的复位等状态迁移。
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(
                        nanoseconds: 1_000_000_000)
                    if Task.isCancelled { return }
                    if handedOff { return }
                    if store.fitConverged { return }
                    fitDebug = await store.fitZoom()
                }
            }
            // v96：模拟器截图自验专用重试——带启动参数
            // -SimShotQishuiLogin 时（GitHub Mac 构建机截
            // 图流程），每 15 秒查一次登录弹窗标题在不在
            // DOM 里：不在就走手动按钮同路 manualOpenLogin
            // 再点一次，最多 6 次；弹窗一出现即停。v95
            // 截图实证：进页自动开只发一次、撞上页面未就
            // 绪时弹窗没开出来，30 秒窗口内再没人重试，
            // 居中至今未验到。无此参数时本段整体不跑，
            // 真机行为零变化。
            .task {
                guard ProcessInfo.processInfo.arguments
                    .contains("-SimShotQishuiLogin") else { return }
                for _ in 0..<6 {
                    try? await Task.sleep(
                        nanoseconds: 15_000_000_000)
                    if Task.isCancelled { return }
                    if handedOff { return }
                    if await store.loginDialogTitlePresent() {
                        return
                    }
                    await manualOpenLogin()
                }
            }
            // v76：离页必复位（取消/下滑关闭/登录成功均走
            // 这里；本 Store 的 webView 单例复用，脏缩放
            // 绝不能带到下次打开）。
            .onDisappear { store.resetZoom() }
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
        // v86：候选（带域名）一并交验证——扁平字典只作
        // 整罐落盘与指纹，验哪枚 sessionid 靠候选逐个试。
        let candidates = await store.readSessionCandidates()
        // v88：收割普查（全域 cookie 名清单、不含值）
        // 随每次验证落盘——候选过滤漏了哪个域/名，普
        // 查行一眼可见。
        let census = await store.readCookieCensus()
        QishuiClient.saveWebLoginCensus(census)
        let ok = await QishuiClient.shared
            .acceptWebLoginCookies(cookies, candidates: candidates)
        // v109：网页整罐现登现收——cookies 扁平字典本
        // 就是两域全量收割产物，会话键检出且验证跑完
        // 即整罐落盘（qishui.web.fullJar），**不论验证
        // 结论**：本实验验的正是旧验证口径可能拒掉的
        // 那份会话，收割不被它否决（见 V109-NOTES）。
        // v111：同拍 census 一并传入，探针行带分域在场
        // 表（见 V111-NOTES）。
        QishuiClient.saveWebFullJar(cookies, census: census)
        // v112：同拍把候选表（带域名）另存
        // `qishui.web.sessionCandidates`——网页通道
        // 「裸发」（只带一枚 sessionid，见 V112-
        // NOTES）的候选来源；扁平整罐分不清哪枚落
        // 哪个域，裸发摘值必须靠这张带域名的表。
        QishuiClient.saveWebSessionCandidates(candidates)
        validating = false
        refreshDiag()
        if harvestMode {
            // v110：收割模式——整罐已落盘即达标，accept
            // 结论不否决、页面不自关（旧会话正是被 /me
            // 口径认过的那枚，自关会把新鲜登录堵死，
            // 见 V110-NOTES）；提示用户手动关页同步。
            hint = "已收割整罐，可以点『取消』关闭页面、回首页同步"
        } else if ok {
            handedOff = true
            dismiss()
        } else {
            hint = "已检测到登录，但原生接口没认这份会话——可以先在网页里确认已登录，再点一次检测。"
        }
    }

    /// v88：诊断小字刷新——全从落盘读回（QishuiClient
    /// 的 v88 诊断口），页面状态不持有原件。
    /// v90：顺序反转——验证逐发（最新在前）置顶、普查
    /// （已压缩）殿后：v89 设备实证普查长文把判读行埋
    /// 在小滚动块底部，滑不到等于没记。
    private func refreshDiag() {
        var lines = QishuiClient.webLoginAttemptLines()
        if let census = QishuiClient.webLoginCensusSummary() {
            lines.append(census)
        }
        // v109：整罐收割探针行（网罐名 + 网罐指）殿后
        // 一行——收割落盘后本页即可见，不必等收藏轮转。
        if let fullJar = QishuiClient.webFullJarProbeLine() {
            lines.append(fullJar)
        }
        diagLines = lines
    }

    /// v75：轮询同一拍的自动点登录——还没检测到会话、
    /// 还没点开过时才试：clicked → 置位 + 留提示；
    /// already → 只置位（不扰 hint）；notfound → 不置位，
    /// 下一拍再试，hint 不动防闪烁。
    private func autoOpenLoginIfNeeded() async {
        guard !handedOff, !loginOpenAttempted else { return }
        let cookies = await store.readSessionCookies()
        let hasSession = Self.sessionKeys.contains {
            !(cookies[$0] ?? "").isEmpty
        }
        guard !hasSession else { return }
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

    /// v75：手动「打开登录弹窗」——三种结果都给一句提示。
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
            hint = "没找到登录按钮——双指捏合把页面缩小一点，点右上角的『登录/注册』。"
        }
    }
}

/// 持有 WKWebView 实例的小盒子：representable 负责创建，
/// 页面负责经它读 cookie / 刷新。cookie 读取只取
/// douyin.com / qishui.com 域（合作平台与 passport 跳转
/// 落在这两系域名上），其余域一律不碰。
final class QishuiWebViewStore: ObservableObject {
    var webView: WKWebView?

    /// v90：fit 状态机（跨拍记忆，fitZoomMeasured 用）——
    /// fitDialogSeen 本会话量到过弹窗；fitAbsentStreak
    /// 弹窗消失连续拍数（≥2 才认真关，防判据漏检单拍
    /// 误判关弹窗）；fitDashboardRestored 关弹窗后已复
    /// 位 1.0（复位后不再走整页兜底缩放仪表盘）；
    /// fitConverged 码锚已合（快拍据此停手）；fitInFlight
    /// / lastFitLine 是 1 秒快拍与 2.5 秒主拍的并发护栏。
    private var fitDialogSeen = false
    private var fitAbsentStreak = 0
    private var fitDashboardRestored = false
    private(set) var fitConverged = false
    private var fitInFlight = false
    private var lastFitLine = "fit:未量"
    /// v93：上次对标题调 scrollIntoView 的时刻（节流
    /// ≥1 秒一发，见 fitZoomMeasured 的居中步）。
    private var lastTitleCenterAt: Date?

    /// v75 JS 其一（单一来源，Coordinator 与本类共用）：
    /// 改写 viewport——该站写死 maximum-scale=1、
    /// user-scalable=no 禁缩放，桌面宽版式下右上角
    /// 「登录/注册」溢出屏幕点不到；改后允许捏合缩放。
    static let viewportFixJS = #"(function(){var m=document.querySelector('meta[name="viewport"]');if(!m){m=document.createElement('meta');m.setAttribute('name','viewport');document.head.appendChild(m);}m.setAttribute('content','width=device-width, initial-scale=1, minimum-scale=0.25, maximum-scale=5, user-scalable=yes');return 'ok';})()"#

    /// v75 JS 其二（单一来源）：点开登录弹窗。先判已开
    /// （页面上已有可见的「获取验证码 / 验证码登录」=
    /// 弹窗在场）回 "already" 绝不点，防把弹窗点关；
    /// 否则找文本恰为「登录/注册」或「登录」的最短可见
    /// 元素点击回 "clicked"；找不到回 "notfound"。
    static let openLoginJS = #"""
        (function(){
          function vis(e){if(!e)return false;var r=e.getBoundingClientRect();var s=getComputedStyle(e);return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden';}
          var all=document.querySelectorAll('div,span,a,button,input');
          for(var i=0;i<all.length;i++){var t=(all[i].innerText||all[i].value||'');if(vis(all[i])&&(t.indexOf('获取验证码')>=0||t.indexOf('验证码登录')>=0)){return 'already';}}
          var cand=document.querySelectorAll('a,button,div,span');
          var best=null;
          for(var j=0;j<cand.length;j++){var e=cand[j];if(!vis(e))continue;var tx=(e.innerText||'').trim();if(tx==='登录/注册'||tx==='登录'){if(!best||tx.length<(best.innerText||'').trim().length){best=e;}}}
          if(best){best.click();return 'clicked';}
          return 'notfound';
        })()
        """#

    func reload() {
        webView?.reload()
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

    /// v75：注入 viewport 改写（轮询/手动兜底用；
    /// 主注入点在 Coordinator 的 didFinish）。
    func applyViewportFix() async {
        _ = await evaluateJS(Self.viewportFixJS)
    }

    /// v75：试着点开登录弹窗，回 "clicked" / "already" /
    /// "notfound"（失败与空结果按 "notfound" 处理）。
    func tryOpenLogin() async -> String {
        let r = await evaluateJS(Self.openLoginJS)
        return r.isEmpty ? "notfound" : r
    }

    /// v96：登录弹窗在场判据（仅模拟器截图自验的重试
    /// 循环用）——可见元素文本含「登录汽水音乐合作平
    /// 台」即在场，与 fit 量测 JS 的标题查找同口径。
    func loginDialogTitlePresent() async -> Bool {
        await evaluateJS(Self.dialogTitlePresentJS) == "present"
    }

    /// v96 JS：弹窗标题在场探测（配 loginDialogTitle
    /// Present 用）。回 "present" / "absent"。
    private static let dialogTitlePresentJS = """
    (function(){
      function vis(e){if(!e)return false;var r=e.getBoundingClientRect();var s=getComputedStyle(e);return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden';}
      var els=document.querySelectorAll('div,span,p,h1,h2,h3,h4');
      for(var i=0;i<els.length;i++){
        var e=els[i];
        if(!vis(e)){continue;}
        if((e.innerText||'').indexOf('登录汽水音乐合作平台')>=0){return 'present';}
      }
      return 'absent';
    })()
    """

    /// v80：缩放改「量弹窗本身」——轮询 JS 在判出弹窗
    /// 在场（dialogOpen 判据与 v75 起逐字同）时，从标记
    /// 元素向上爬到第一个 offsetWidth ≥ 600 的祖先当作
    /// 弹窗卡片，回传其可视矩形 dlgL/dlgW；Swift 按比
    /// 例收敛：z' = clamp(pageZoom × bounds.width /
    /// dlgW, 0.20, 1.0)，弹窗可视宽恰好贴合屏宽；
    /// dlgL 偏离左缘超 ±6pt 时同轮用 contentOffset.x
    /// += dlgL 把弹窗左缘拉回屏幕左缘，靠下一轮复测
    /// 收敛。差 > 0.02 才赋值——用户手动捏合到位后矩
    /// 形已合屏、公式自然停手，不再跟手指打架（v79 的
    /// lw 公式量的是版面宽：该站版面宽≈设备宽得出
    /// ≈1.0，1000px 定宽弹窗居中溢出根本没被量到）。
    /// 弹窗关闭的复位：v80 在无弹窗支，v84 追加修正
    /// 已撤（见函数末段），只保留离页 resetZoom。JS
    /// 的 w/lw 字段本版一并删净。
    /// v84：行为逐字不变，只把每拍实测回带成一行诊断
    /// 给页面小字（fit 真机仍未生效、用户仍须捏住扫码，
    /// 先取证再动公式）：无 webView / JS 无回值 / 弹窗
    /// 在但卡未找到（未找到标记）/ 无弹窗·不复位
    /// / 量到卡（dlgW·dlgL·pageZoom 读回→应用后读回·
    /// 目标·已应用还是差门跳过·是否挪位）。
    /// v84 追加修正：无弹窗支停掉每拍无条件复位（判据
    /// 漏检时正是它把用户捏住的缩放拉回，候选 1），只
    /// 回诊断不动 pageZoom / contentOffset。
    /// v88：兜底贴合——弹窗量不到时（竖屏真机常态：
    /// 判据漏检、疑弹窗藏在 iframe 里）改按整页内容
    /// 宽算：JS 同拍带回 cw（documentElement/body 的
    /// scrollWidth、全元素最大 offsetWidth、同源
    /// iframe 内宽取大）与 iw（innerWidth），cw 溢出
    /// iw 时目标 = iw / cw 直接贴合整页，二维码整页
    /// 可见不必手捏；诊断行带 CW/IW/目标/来源（弹
    /// 窗/兜底/无）。子帧覆盖说明：evaluateJavaScript
    /// 只在主帧执行、WKWebView 无公开的全帧枚举
    /// API；pageZoom 缩的是整页（含 iframe），主帧
    /// 量到的整页宽已够定目标，故兜底只靠主帧。
    /// v89：兜底 CW 口径修正——v88 真机实证 CW=21705：
    /// 「全元素最大 offsetWidth」项逮到一个离屏巨型元
    /// 素，目标缩放被钳到 0.20、整页缩成左上角小缩略
    /// 图，比不贴合还糟。本版 CW 只取根文档滚动宽
    /// （documentElement.scrollWidth 与 body.scrollWidth
    /// 取大），删最大元素宽项与 iframe 宽项；再加可信
    /// 门：CW > 3000 或 CW ≤ IW 一律判不可信——不做兜
    /// 底贴合、fit 行记「CW不可信」带原值。弹窗量到卡
    /// 时仍走弹窗贴合优先（不变），兜底只在没量到弹
    /// 窗卡且 CW 可信时才发。
    /// v90：fit 入口（并发护栏）——1 秒快拍与 2.5 秒主
    /// 拍可能同拍撞上，测量不重入：忙时回上次行。
    /// v91：量法换码锚（见 fitZoomMeasured 注）：并集
    /// 废除，弹窗卡片改由二维码元素向上爬祖先定位。
    /// v92：弹窗居中（见 fitZoomMeasured 注）：兜底只
    /// 贴宽不居中、弹窗钉左缘被切，按弹窗标题中心逐
    /// 拍挪 contentOffset.x 居中。
    /// v93：居中换 scrollIntoView（见 fitZoomMeasured
    /// 注）：手算挪位口径废除，改让 WebKit 滚动机自
    /// 己把标题滚进视口正中。
    /// v94：中差改 JS 内同空间计算（见 fitZoomMeasured
    /// 注）：v93 的 Swift 侧混算坐标空间、中差假报 0，
    /// scrollIntoView 从未触发。
    func fitZoom() async -> String {
        guard let webView else { return "fit:无webView" }
        if fitInFlight { return lastFitLine }
        fitInFlight = true
        defer { fitInFlight = false }
        let line = await fitZoomMeasured(webView: webView)
        lastFitLine = line
        return line
    }

    /// v91：fit 实测——并集量法废除（v90 真机实证：落地
    /// 页正文里也有「扫码登录」等标记词，并集把全页元素
    /// 并成巨型矩形、顶跑到 y=1224、目标缩放钳死 0.20、
    /// 弹窗根本不在画面里）。改码锚量法：JS 先判弹窗在
    /// 场（标记口径同 openLoginJS），在场才找二维码锚
    /// 点——可见 canvas/img、布局宽高均在 100–280 且近
    /// 方形（|w−h|≤30）、位于页面布局顶部 1000px 内；
    /// 自锚点向上爬 ≤8 层，第一个 offsetWidth 在
    /// 600–1400 的祖先即弹窗卡片。Swift 按卡片矩形贴
    /// 合（v80 老公式：目标 = clamp(pz0 × 屏宽 / 卡宽,
    /// 0.20, 1.0)；卡左缘偏离 >6pt 同拍挪
    /// contentOffset.x；差门 0.02；跨拍复测收敛、合上
    /// 停手不跟手动捏合打架）。弹窗在场但码锚量不到
    /// （验证码页签无码 / 码未渲染）→ 退 v89 整页兜底；
    /// 弹窗开→关迁移（连续 2 拍不在场才认关、复位 1.0
    /// 一次）与 v84 无弹窗不复位规矩不变。
    /// v93：居中步重做——v92 真机实证：Swift 按标题
    /// rect 手算 (中心差)/缩放 修 contentOffset.x，
    /// fit 行自报「·已居中」而截图里卡片仍钉左缘被
    /// 切：量到的 rect 与视觉位置根本对不上（pageZoom
    /// 下坐标空间混杂），手算口径不再迭代。改走
    /// WebKit 自家滚动机：弹窗在场期间逐拍量标题 rect
    /// 中心与视口中心（同为 getBoundingClientRect /
    /// innerWidth 客户端坐标），横向差 >14pt 且本拍
    /// 没动过缩放/卡位、上次调用距今 ≥1 秒时，对标题
    /// 元素调 scrollIntoView({block:"center",
    /// inline:"center"}) 让它自己滚到正中；差 ≤14pt
    /// 停手。fit 行不再自报居中，只缀原始量值：题[L
    /// T W H]（客户端坐标整数）、sx（scrollX）、
    /// vvS（visualViewport.scale）、中差N（同 rect
    /// 口径的横向差），下轮定因靠原值。标题量不到则
    /// 不缀、行为与 v91 逐字同。
    /// v94：中差口径纠错——v93 的中差在 Swift 侧以
    /// rect 中心（视觉视口 CSS 像素，pz0.34 时视口
    /// 约 1300 CSS px 宽）减 iw/2（点口径 442/2），
    /// 两空间混算，设备实证假报 0 而弹窗实偏左。改
    /// 由 JS 在同一空间内算 delta = rect 中心 −
    /// visualViewport.width/2 回传（tdelta），Swift
    /// 只取数判门；fit 行 vvS 换 vvW（visualViewport
    /// .width 整数，pz0.34 时应约 1300）。
    private func fitZoomMeasured(
        webView: WKWebView
    ) async -> String {
        let js = """
        (function(){
          function vis(e){if(!e)return false;var r=e.getBoundingClientRect();var s=getComputedStyle(e);return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden';}
          var marker=false;
          var all=document.querySelectorAll('div,span,a,button,input');
          for(var i=0;i<all.length;i++){var t=all[i].innerText||all[i].value||'';if(vis(all[i])&&(t.indexOf('获取验证码')>=0||t.indexOf('验证码登录')>=0||t.indexOf('登录汽水音乐合作平台')>=0)){marker=true;break;}}
          var card=null;
          if(marker){
            var media=document.querySelectorAll('canvas,img');
            for(var j=0;j<media.length&&!card;j++){
              var e=media[j];
              var w=e.offsetWidth||0,h=e.offsetHeight||0;
              if(w<100||w>280||h<100||h>280||Math.abs(w-h)>30){continue;}
              if(!vis(e)){continue;}
              var r=e.getBoundingClientRect();
              if(r.top+(window.pageYOffset||0)>=1000){continue;}
              var node=e;
              for(var lvl=0;lvl<8;lvl++){
                node=node.parentElement;
                if(!node){break;}
                var ow=node.offsetWidth||0;
                if(ow>=600&&ow<=1400){var cr=node.getBoundingClientRect();card={l:cr.left,t:cr.top,w:cr.width};break;}
              }
            }
          }
          var title=null;
          var titleRaw=null;
          if(marker){
            var tEls=document.querySelectorAll('div,span,p,h1,h2,h3,h4');
            var tBest=null;
            for(var k=0;k<tEls.length;k++){
              var te=tEls[k];
              if(!vis(te)){continue;}
              var tt=te.innerText||'';
              if(tt.indexOf('登录汽水音乐合作平台')<0){continue;}
              if(!tBest||tt.length<(tBest.innerText||'').length){tBest=te;}
            }
            if(tBest){var tr=tBest.getBoundingClientRect();titleRaw=tr;title={l:Math.round(tr.left),t:Math.round(tr.top),w:Math.round(tr.width),h:Math.round(tr.height)};}
          }
          var cw=Math.max(
            document.documentElement ? (document.documentElement.scrollWidth || 0) : 0,
            document.body ? (document.body.scrollWidth || 0) : 0);
          return JSON.stringify({cardL:card?card.l:null, cardT:card?card.t:null, cardW:card?card.w:null, marker:marker, title:title, sx:Math.round(window.scrollX||0), vvw:(window.visualViewport?Math.round(window.visualViewport.width):null), tdelta:(titleRaw&&window.visualViewport)?Math.round(titleRaw.left+titleRaw.width/2-window.visualViewport.width/2):null, cw:cw, iw:window.innerWidth});
        })()
        """
        let raw = await evaluateJS(js)
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let marker = obj["marker"] as? Bool else {
            return "fit:JS无回值 pz\(Self.zoomText(webView.pageZoom))"
        }
        let pz0 = webView.pageZoom
        let cw = obj["cw"] as? CGFloat ?? 0
        let iw = obj["iw"] as? CGFloat
            ?? webView.bounds.width
        // v93：弹窗标题原始量值 + scrollIntoView 居中——
        // v92 的手算挪位（rect 中心差 / 缩放 → 修
        // contentOffset.x）真机自报已居中而卡片仍钉左
        // 缘，量值与视觉对不上，整套废除。这里只做两
        // 件可核的事：① 把标题 rect（客户端坐标整数）
        // / scrollX / visualViewport.scale / 同口径横
        // 向中差原样缀进 fit 行，下轮定因靠原值，不再
        // 自报「已居中」；② 横向中差 >14pt、本拍没动
        // 过视图（缩放/挪卡由调用点以 viewMoved 告知）、
        // 距上次调用 ≥1 秒时，对标题元素发一次
        // scrollIntoView，让 WebKit 滚动机把它带到视
        // 口正中，收敛靠下拍复量同口径中差 ≤14 停手。
        // v94：中差改认 JS 同空间回传的 tdelta、
        // fit 行 vvS 换 vvW（见 titleDelta 处注）。
        let titleObj = obj["title"] as? [String: Any]
        let titleL = titleObj?["l"] as? Int
        let titleT = titleObj?["t"] as? Int
        let titleW = titleObj?["w"] as? Int
        let titleH = titleObj?["h"] as? Int
        // v94：中差只认 JS 回传的 tdelta——v93 在
        // Swift 侧拿客户端坐标的 rect 中心减点口径的
        // iw/2，两套坐标空间混算：设备实证 rect 中心
        // 221 恰撞点中心 221，中差假报 0、弹窗明明
        // 偏左 ~146pt 而 scrollIntoView 永不触发。
        // tdelta 已在 JS 内以 visualViewport.width
        // 同空间（rect 同为视觉视口 CSS 像素）算完
        // 回传，这里只取数，Swift 不再自算。
        let titleDelta: CGFloat? =
            (obj["tdelta"] as? Int).map { CGFloat($0) }
        var titleSuffix = ""
        if let titleL, let titleT, let titleW, let titleH {
            let sx = obj["sx"] as? Int ?? 0
            titleSuffix = " 题[\(titleL) \(titleT)"
                + " \(titleW) \(titleH)] sx\(sx)"
            if let vvw = obj["vvw"] as? Int {
                titleSuffix += " vvW\(vvw)"
            }
            if let delta = titleDelta {
                titleSuffix += " 中差\(Int(delta))"
            }
        }
        func centerTitleIfNeeded(viewMoved: Bool) async {
            guard let delta = titleDelta, abs(delta) > 14,
                  !viewMoved else { return }
            if let last = self.lastTitleCenterAt,
               Date().timeIntervalSince(last) < 1 { return }
            self.lastTitleCenterAt = Date()
            _ = await self.evaluateJS(
                Self.titleScrollIntoViewJS)
        }
        // v91：码锚贴合（弹窗在场且卡片量到）——v80 老
        // 公式：目标只按卡宽算、卡左缘拉回屏左；缩放差
        // ≤0.02 且左缘偏离 ≤6pt 判「已合」停手。
        if marker,
           let cardW = obj["cardW"] as? CGFloat, cardW > 0,
           let cardL = obj["cardL"] as? CGFloat,
           let cardT = obj["cardT"] as? CGFloat {
            fitDialogSeen = true
            fitAbsentStreak = 0
            fitDashboardRestored = false
            let target = min(1, max(0.20,
                pz0 * webView.bounds.width / cardW))
            let applied = abs(pz0 - target) > 0.02
            let needNudge = abs(cardL) > 6
            // v93：居中未收敛（标题中差 >14）不算合——
            // 快拍继续跟进 scrollIntoView（只作收敛门，
            // 不再拿它算任何位移）。
            let needCenter = titleDelta
                .map { abs($0) > 14 } ?? false
            if !applied && !needNudge && !needCenter {
                fitConverged = true
                return "fit:码锚 W\(Int(cardW)) L\(Int(cardL))"
                    + " T\(Int(cardT))"
                    + " pz\(Self.zoomText(pz0))"
                    + " 目标\(Self.zoomText(target))"
                    + " 已合"
                    + " 源码锚 CW\(Int(cw)) IW\(Int(iw))"
                    + titleSuffix
            }
            fitConverged = false
            if applied {
                webView.pageZoom = target
            }
            var nudged = false
            if needNudge {
                webView.scrollView.contentOffset.x += cardL
                nudged = true
            }
            // 本拍动过缩放/卡位时不发 scrollIntoView（防
            // 两套位移同拍打架），下一拍再居中。
            await centerTitleIfNeeded(
                viewMoved: applied || nudged)
            return "fit:码锚 W\(Int(cardW)) L\(Int(cardL))"
                + " T\(Int(cardT))"
                + " pz\(Self.zoomText(pz0))→\(Self.zoomText(webView.pageZoom))"
                + " 目标\(Self.zoomText(target))"
                + (applied ? " 已应用" : " 差门跳过")
                + (nudged ? " 挪位" : "")
                + " 源码锚 CW\(Int(cw)) IW\(Int(iw))"
                + titleSuffix
        }
        // v89：CW 可信门——根文档滚动宽正常应在数千以
        // 内且大于可视宽；越界（>3000）或不大于 IW 都说明
        // 量到的不是版面宽，兜底不许据此缩放（v88 的
        // 21705 缩略图事故防线），fit 行记「CW不可信」带原值。
        let cwSane = cw <= 3000 && cw > iw
        // v91：弹窗在场但码锚没量到（验证码页签无码 /
        // 码未渲染完）——在场先记下（关弹窗迁移据此判），
        // 退 v89 整页兜底贴合；CW 不可信则本拍不动、等
        // 码锚下一拍命中。
        if marker {
            fitDialogSeen = true
            fitAbsentStreak = 0
            fitDashboardRestored = false
            fitConverged = false
            if cwSane, cw > iw * 1.02, iw > 0 {
                let target = min(1, max(0.20, iw / cw))
                let applied = abs(pz0 - target) > 0.02
                if applied {
                    webView.pageZoom = target
                }
                // 本拍改了缩放就不发 scrollIntoView，
                // 下一拍再居中（v93 居中步，兜底同样走）。
                await centerTitleIfNeeded(viewMoved: applied)
                return "fit:弹窗在·码未锚·兜底"
                    + " CW\(Int(cw)) IW\(Int(iw))"
                    + " pz\(Self.zoomText(pz0))→\(Self.zoomText(webView.pageZoom))"
                    + " 目标\(Self.zoomText(target))"
                    + (applied ? " 已应用" : " 差门跳过")
                    + " 源兜底"
                    + titleSuffix
            }
            await centerTitleIfNeeded(viewMoved: false)
            return "fit:弹窗在·码未锚 pz\(Self.zoomText(pz0))"
                + " CW\(Int(cw)) IW\(Int(iw))"
                + (cwSane ? "" : " CW不可信")
                + " 源无"
                + titleSuffix
        }
        // v90：弹窗开→关迁移——本会话量到过弹窗、现在连
        // 续量不到：第 1 拍只计数不动（防判据漏检单拍误
        // 判），第 2 拍确认关弹窗（登录成功进仪表盘），
        // 复位 pageZoom 1.0 + offset 归零一次；复位后进
        // 「已复位」稳态，不再走整页兜底缩放仪表盘。
        if fitDialogSeen && !fitDashboardRestored {
            fitAbsentStreak += 1
            if fitAbsentStreak >= 2 {
                if webView.pageZoom != 1 {
                    webView.pageZoom = 1
                }
                if webView.scrollView.contentOffset != .zero {
                    webView.scrollView.contentOffset = .zero
                }
                fitDashboardRestored = true
                fitDialogSeen = false
                fitAbsentStreak = 0
                fitConverged = false
                return "fit:弹窗已关·复位 pz1.00"
                    + " CW\(Int(cw)) IW\(Int(iw)) 源无"
            }
            return "fit:弹窗待确认 pz\(Self.zoomText(pz0))"
                + " CW\(Int(cw)) IW\(Int(iw)) 源无"
        }
        if fitDashboardRestored {
            // 仪表盘稳态：v84 规矩只回诊断、不动缩放。
            return "fit:无弹窗·已复位 pz\(Self.zoomText(pz0))"
                + " CW\(Int(cw)) IW\(Int(iw)) 源无"
        }
        // v88 兜底（v89 加可信门）：弹窗从未量到且整页内
        // 容宽可信地溢出可视宽时，按 iw / cw 贴合整页；
        // 差门与码锚路同（>0.02 才写），量值稳定后停手。
        if cwSane, cw > iw * 1.02, iw > 0 {
            let target = min(1, max(0.20, iw / cw))
            let applied = abs(pz0 - target) > 0.02
            if applied {
                webView.pageZoom = target
            }
            return "fit:兜底"
                + " CW\(Int(cw)) IW\(Int(iw))"
                + " pz\(Self.zoomText(pz0))→\(Self.zoomText(webView.pageZoom))"
                + " 目标\(Self.zoomText(target))"
                + (applied ? " 已应用" : " 差门跳过")
                + " 源兜底"
        }
        // v84 追加修正：页面开着时无弹窗支不复位——
        // 弹窗判据漏检的拍若无条件写回 1.0/.zero，会把
        // 用户正捏住的缩放一松手就拉回去（失效候选 1）。
        // 该支只回诊断、不动视图；复位只保留离页路径
        // （onDisappear → resetZoom）与上面的关弹窗迁移。
        return "fit:无弹窗·不复位 pz\(Self.zoomText(pz0))"
            + " CW\(Int(cw)) IW\(Int(iw))"
            + (cwSane ? "" : " CW不可信")
            + " 源无"
    }

    /// v93：标题 scrollIntoView JS——定位口径与 fit
    /// 量测 JS 的标题查找逐字同（自有文本含「登录汽
    /// 水音乐合作平台」的可见元素、取最短匹配），命
    /// 中即让 WebKit 滚动机把它滚到视口正中（横竖都
    /// 居中）。回 'ok' / 'none' 仅作执行确认，不进
    /// fit 行。
    private static let titleScrollIntoViewJS = """
    (function(){
      function vis(e){if(!e)return false;var r=e.getBoundingClientRect();var s=getComputedStyle(e);return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden';}
      var els=document.querySelectorAll('div,span,p,h1,h2,h3,h4');
      var best=null;
      for(var i=0;i<els.length;i++){
        var e=els[i];
        if(!vis(e)){continue;}
        var t=e.innerText||'';
        if(t.indexOf('登录汽水音乐合作平台')<0){continue;}
        if(!best||t.length<(best.innerText||'').length){best=e;}
      }
      if(best){best.scrollIntoView({block:'center',inline:'center'});return 'ok';}
      return 'none';
    })()
    """

    /// v84：诊断小字用缩放值格式（两位小数）。
    private static func zoomText(_ z: CGFloat) -> String {
        String(format: "%.2f", z)
    }

    /// v76：离页复位——把 pageZoom 还回 1.0（同步，主线
    /// 程调用；onDisappear / 取消 / 成功关页均经此）。
    /// v80：contentOffset 一并归零，防弹窗对齐位移被
    /// 带进下次打开（webView 单例复用）。
    func resetZoom() {
        guard let webView else { return }
        if webView.pageZoom != 1 {
            webView.pageZoom = 1
        }
        if webView.scrollView.contentOffset != .zero {
            webView.scrollView.contentOffset = .zero
        }
        // v90：fit 状态机一并复位，下次打开从「未量」起步。
        fitDialogSeen = false
        fitAbsentStreak = 0
        fitDashboardRestored = false
        fitConverged = false
        lastTitleCenterAt = nil
        lastFitLine = "fit:未量"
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

    /// v86：候选制收割——sessionid / sessionid_ss 连同
    /// 各自的 cookie 域名一并带回（readSessionCookies 的
    /// 扁平字典按名覆盖、跨域同名只剩一枚，原生拉可能
    /// 拿错域的那枚回空信封，v85 定界）。域名/取值域与
    /// 扁平路一致（douyin.com / qishui.com 系）。
    func readSessionCandidates() async -> [QishuiSessionCandidate] {
        guard let webView else { return [] }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [QishuiSessionCandidate] = []
        for cookie in all
        where (cookie.domain.contains("douyin.com")
                || cookie.domain.contains("qishui.com"))
            && (cookie.name == "sessionid"
                || cookie.name == "sessionid_ss")
            && !cookie.value.isEmpty {
            result.append(QishuiSessionCandidate(
                domain: cookie.domain, name: cookie.name,
                value: cookie.value))
        }
        return result
    }

    /// v88：收割普查——webview 存储里全部 cookie 的
    /// 「域名 → 名」清单：不分域（候选过滤之外的域也
    /// 收）、绝不记值。候选若漏了关键域/名，靠它定界。
    func readCookieCensus() async -> [String: [String]] {
        guard let webView else { return [:] }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let all: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        var names: [String: Set<String>] = [:]
        for cookie in all {
            names[cookie.domain, default: []].insert(cookie.name)
        }
        return names.mapValues { $0.sorted() }
    }
}

private struct QishuiWebView: UIViewRepresentable {
    let store: QishuiWebViewStore

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = store.webView {
            existing.navigationDelegate = context.coordinator
            return existing
        }
        let configuration = WKWebViewConfiguration()
        // 持久化数据存储：网页登录态在本 App 内留存（收割靠的也是它）。
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        // 桌面 Safari UA：让官网渲染完整的桌面网页登录 UI
        // （与网易官网登录页同串、同口径）。
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) " +
            "Version/17.4 Safari/605.1.15"
        // v112：初始页改回 music.douyin.com——v111 换
        // www.qishui.com 设备实证只有 App 下载落地页、
        // 根本没有登录（用户 12:19「只有下载页 没有
        // 登陆页」）；Mineradio 的网页收割面本来就是
        // music.douyin.com（取证报告 §3.1 路线 1），
        // 其会话落 .douyin.com 域的问题由通道「裸发」
        // 解（把 sessionid 一枚以 .qishui.com 域写仓
        // 发射，见 V112-NOTES），不靠换登录页。
        if let url = URL(string: "https://music.douyin.com/") {
            webView.load(URLRequest(url: url))
        }
        store.webView = webView
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    /// v75：页面加载完成即注入 viewport 改写（与 Store
    /// 共用同一份 JS 常量）；失败静默，不挡页面使用。
    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(
                QishuiWebViewStore.viewportFixJS,
                completionHandler: nil)
        }
    }
}
