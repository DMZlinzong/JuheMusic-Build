import CoreImage
import CoreImage.CIFilterBuiltins
import Photos
import SwiftUI
import WebKit

/// v140：汽水扫码登录页——干净居中大二维码 + 一行
/// 提示 + 状态 + 重新获取（安卓 SodaLoginActivity
/// 同口径）。隐藏 WKWebView 加载自备 HTML 走官方
/// SDK 路线（sdk-glue → ttwid → get_qrcode → 3 秒
/// 轮询 check_qrconnect，限流 code=7 退避 15→60
/// 秒、网络异常退避 5→30 秒，退避期不重取码——
/// 安卓真机「请求太频繁」教训）；二维码内容为汽水
/// App 专用扫码入口，Swift 侧渲染；confirmed 后
/// 从 httpCookieStore 收割会话 cookie（跟随
/// redirect_url），SodaClient 校验落盘。
struct SodaLoginView: View {
    @ObservedObject var loginService: LoginService
    @StateObject private var model = SodaLoginModel()

    var body: some View {
        VStack(spacing: 16) {
            Text("汽水音乐登录")
                .font(.headline)
            if let image = model.qrImage {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 260, height: 260)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView("正在获取二维码…")
                    .frame(width: 260, height: 260)
            }
            Text("请用汽水音乐 App 扫码并确认登录；"
                + "同一手机可保存二维码后在汽水音乐扫一扫里"
                + "从相册选图。登录态只存本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !model.statusText.isEmpty {
                Text(model.statusText)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
            if model.qrImage != nil {
                Button("保存二维码到相册") {
                    model.saveQRToAlbum()
                }
                .buttonStyle(.borderedProminent)
            }
            Button("重新获取二维码") {
                model.start()
            }
            .buttonStyle(.bordered)
            .disabled(!model.canRefresh)
            Spacer()
        }
        .padding()
        .background {
            SodaHiddenWebView(model: model)
                .frame(width: 1, height: 1)
                .opacity(0.01)
        }
        .onAppear {
            model.onLoginSuccess = {
                loginService.sodaAcceptLoginSuccess()
            }
            model.start()
        }
        .onDisappear {
            model.stop()
        }
    }
}

/// 登录流程状态机（generation 防旧轮回调串话）。
final class SodaLoginModel: NSObject, ObservableObject,
    WKScriptMessageHandler, WKNavigationDelegate {
    @Published var qrImage: UIImage?
    @Published var statusText = ""
    @Published var canRefresh = false
    var onLoginSuccess: (() -> Void)?

    private var webView: WKWebView?
    private var generation = 0
    private var finishing = false
    private var stopped = false

    func attach(webView: WKWebView) {
        self.webView = webView
    }

    func start() {
        generation += 1
        let gen = generation
        finishing = false
        stopped = false
        qrImage = nil
        canRefresh = false
        statusText = "正在准备登录…"
        Task { @MainActor in
            let ready = await SodaClient.shared.ensureDevice()
            guard gen == generation, !stopped else { return }
            guard ready else {
                SodaClient.shared.noteLoginProbe(
                    "device register fail abort qr")
                statusText = "设备注册失败，请检查网络后重新获取"
                canRefresh = true
                return
            }
            await clearQishuiCookies()
            guard gen == generation, !stopped else { return }
            statusText = "正在获取二维码…"
            let html = Self.buildHTML(
                generation: gen,
                device: SodaClient.shared.deviceID,
                install: SodaClient.shared.installID)
            webView?.loadHTMLString(
                html, baseURL: URL(string: "https://api.qishui.com/"))
        }
    }

    func stop() {
        stopped = true
        generation += 1
        webView?.evaluateJavaScript("window.__sodaStop=true;")
    }

    func saveQRToAlbum() {
        guard let qrImage else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited
            else {
                Task { @MainActor in
                    self.statusText = "没有相册权限，无法保存二维码"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(
                    from: qrImage)
            } completionHandler: { success, _ in
                Task { @MainActor in
                    self.statusText = success
                        ? "二维码已存相册，去汽水音乐扫一扫选图确认"
                        : "保存二维码失败，请重试"
                }
            }
        }
    }

    private func allWebCookies() async -> [HTTPCookie] {
        let store = WKWebsiteDataStore.default().httpCookieStore
        return await withCheckedContinuation { continuation in
            store.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
    }

    /// 只清汽水域 cookie，不动其他平台登录态。
    private func clearQishuiCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let names: Set<String> = [
            "passport_csrf_token", "passport_csrf_token_default",
            "sessionid", "sessionid_ss", "sid_guard", "sid_tt",
            "ttwid", "biz_trace_id",
        ]
        let cookies = await allWebCookies()
        for cookie in cookies
        where cookie.domain.hasSuffix("qishui.com")
            && names.contains(cookie.name) {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                store.delete(cookie) {
                    continuation.resume()
                }
            }
        }
    }

    private func collectCookies() async -> String {
        let cookies = await allWebCookies()
        var jar: [String: String] = [:]
        for cookie in cookies
        where cookie.domain.hasSuffix("qishui.com") {
            jar[cookie.name] = cookie.value
        }
        return SodaClient.joinCookies(jar)
    }

    private func tryFinishLogin(gen: Int, redirectURL: String?) {
        guard !finishing, !stopped, gen == generation else { return }
        Task { @MainActor in
            let cookie = await collectCookies()
            guard gen == generation, !stopped else { return }
            if SodaClient.hasSessionCookie(
                SodaClient.parseCookieString(cookie)) {
                finishing = true
                statusText = "登录成功，正在同步收藏…"
                let accepted = await SodaClient.shared
                    .acceptLoginCookies(cookie)
                guard gen == generation, !stopped else { return }
                if accepted {
                    statusText = "登录成功"
                    onLoginSuccess?()
                } else {
                    finishing = false
                    statusText = "登录校验失败，请重新获取二维码重试"
                    canRefresh = true
                }
                return
            }
            if let redirectURL,
               redirectURL.hasPrefix("https://"),
               let url = URL(string: redirectURL) {
                SodaClient.shared.noteLoginProbe(
                    "confirmed no session follow redirect")
                webView?.load(URLRequest(url: url))
            }
            // JS 侧 confirmed 后还会再轮询数次触发本路，
            // cookie 落地后下一轮收割成功。
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard gen == generation, !stopped, !finishing
            else { return }
            let retryCookie = await collectCookies()
            if SodaClient.hasSessionCookie(
                SodaClient.parseCookieString(retryCookie)) {
                tryFinishLogin(gen: gen, redirectURL: nil)
            }
        }
    }

    // MARK: - JS bridge（只回传事件，不回传凭证值）

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any],
              let genText = body["gen"] as? String,
              Int(genText) == generation,
              let event = body["event"] as? String
        else { return }
        let gen = generation
        switch event {
        case "qr":
            let indexURL = body["url"] as? String ?? ""
            guard let content = Self.buildScanLoginURL(indexURL)
            else {
                SodaClient.shared.noteLoginProbe(
                    "qr index url no token")
                statusText = "获取二维码失败，请重新获取"
                canRefresh = true
                return
            }
            qrImage = Self.renderQR(content)
            statusText = qrImage == nil
                ? "二维码生成失败，请重新获取" : "等待扫码…"
            canRefresh = true
            SodaClient.shared.noteLoginProbe("qr rendered")
        case "status":
            statusText = body["text"] as? String ?? statusText
        case "confirmed":
            SodaClient.shared.noteLoginProbe("confirmed")
            let redirect = body["redirect"] as? String
            tryFinishLogin(
                gen: gen,
                redirectURL: (redirect?.isEmpty ?? true)
                    ? nil : redirect)
        case "error":
            let code = body["code"] as? String ?? ""
            SodaClient.shared.noteLoginProbe("error code=\(code)")
            canRefresh = true
            switch code {
            case "2046":
                statusText = "需要额外安全验证：请先在汽水音乐 "
                    + "App 内完成验证，再重新获取二维码"
            case "expired", "2", "timeout":
                statusText = "二维码已过期，请重新获取"
            default:
                let text = body["text"] as? String ?? ""
                statusText = text.isEmpty
                    ? "登录失败，请重新获取二维码" : text
            }
        case "log":
            SodaClient.shared.noteLoginProbe(
                body["text"] as? String ?? "")
        default:
            break
        }
    }

    /// 汽水 App 专用扫码内容：token 取 qrcode_index_url
    /// 的扫码票据（不是轮询票据 data.token）。
    static func buildScanLoginURL(_ indexURL: String) -> String? {
        guard let components = URLComponents(string: indexURL),
              let token = components.queryItems?
                  .first(where: { $0.name == "token" })?.value,
              !token.isEmpty
        else { return nil }
        return "https://bff-pc.qishui.com/light/invoke/scan_login"
            + "?token=" + SodaClient.urlEncode(token)
            + "&os=Windows&computer_name=MB%20iOS"
    }

    static func renderQR(_ content: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(
            by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cgImage = context.createCGImage(
            scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private static func buildHTML(
        generation: Int, device: String, install: String
    ) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8"></head><body>
        <script>window.__SODA_CFG={gen:"\(generation)",device:"\(device)",install:"\(install)"};</script>
        <script src="https://lf-headquarters-speed.yhgfb-cn-static.com/obj/rc-client-security/web/glue/1.0.0.36/sdk-glue.js"></script>
        <script>\(loginJS)</script>
        </body></html>
        """
    }

    /// 官方 SDK 路线登录页逻辑（协议事实重写，安卓
    /// SodaLoginActivity.LOGIN_JS 同口径）：sdk-glue
    /// 初始化 → trace/portrait/source_info → ttwid →
    /// get_qrcode → 3 秒轮询；code=7 退避 15→60 秒、
    /// 网络异常退避 5→30 秒，退避不重取码。
    private static let loginJS = #"""
    (function(){
    var cfg=window.__SODA_CFG, GEN=cfg.gen;
    function post(event,extra){try{var m={gen:GEN,event:event};
      if(extra){for(var k in extra)m[k]=extra[k];}
      window.webkit.messageHandlers.sodaBridge.postMessage(m);}catch(e){}}
    function log(m){post('log',{text:m});}
    function status(m){post('status',{text:m});}
    function fail(c,m){post('error',{code:c,text:m||''});}
    function hex(n){var s='';for(var i=0;i<n;i++){
      s+=('0'+Math.floor(Math.random()*256).toString(16)).slice(-2);}return s;}
    function uuid(){return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'
      .replace(/[xy]/g,function(c){var r=Math.random()*16|0;
      return (c=='x'?r:(r&0x3|0x8)).toString(16);});}
    var trace=hex(4);
    var portrait=uuid()+'.login';
    document.cookie='biz_trace_id='+trace+'; path=/; Secure; SameSite=Lax';
    var sdkCfg={self:{aid:386088,pageId:24554},
      bdms:{aid:386088,paths:['/passport']}};
    var sdkNames=['sdkGlue','SdkGlue','__sdk_glue__','bdms','BDMS','__bdms'];
    var sdkInit='none';
    for(var i=0;i<sdkNames.length;i++){
      var g=window[sdkNames[i]];
      if(!g)continue;
      try{
        if(typeof g.init==='function'){g.init(sdkCfg);sdkInit=sdkNames[i]+'.init';}
        else if(typeof g==='function'){g(sdkCfg);sdkInit=sdkNames[i]+'()';}
        else sdkInit=sdkNames[i]+':present';
      }catch(e){sdkInit=sdkNames[i]+':err';}
      break;
    }
    log('sdk-glue '+sdkInit);
    function sdkVer(keys){for(var i=0;i<keys.length;i++){
      var v=window[keys[i]];if(v)return String(v);}return '0';}
    var pZt=sdkVer(['__p_zt','p_zt','__sdk_zt_version']);
    var pBd=sdkVer(['__p_bd','p_bd','__bdms_version']);
    function sourceInfo(){
      var info={hardwareConcurrency:navigator.hardwareConcurrency||0,
        webdriver:!!navigator.webdriver,
        plugins:(navigator.plugins?navigator.plugins.length:0),
        innerWidth:window.innerWidth,innerHeight:window.innerHeight,
        notification:(window.Notification?Notification.permission:'default'),
        request_host:location.origin,pathname:location.pathname,
        ts:String(Date.now()).split('').reverse().join('')};
      var s=JSON.stringify(info),out='';
      for(var i=0;i<s.length;i++){
        out+=('0'+(s.charCodeAt(i)^5).toString(16)).slice(-2);}
      return out;
    }
    var srcInfo=sourceInfo();
    function cookieVal(name){
      var m=document.cookie.match(new RegExp('(^|; )'+name+'=([^;]*)'));
      return m?decodeURIComponent(m[2]):'';
    }
    function passportHeaders(withBody){
      var h={'Accept':'application/json, text/javascript',
        'x-tt-passport-csrf-token':cookieVal('passport_csrf_token')
          ||cookieVal('passport_csrf_token_default'),
        'x-tt-passport-verify-portrait':portrait,
        'x-tt-passport-trace-id':trace};
      if(withBody)h['Content-Type']='application/x-www-form-urlencoded';
      return h;
    }
    function commonQuery(){
      var q={aid:'386088',passport_jssdk_version:'2.4.13',
        passport_jssdk_type:'normal',is_from_ttaccountsdk:'1',
        account_sdk_source:'web',language:'zh',is_new_login:'1',
        is_from_iesaccountsaas:'1',device_platform:'PC',
        version_code:'3.7.0',device_id:cfg.device,did:cfg.device,
        install_id:cfg.install,iid:cfg.install,biz_trace_id:trace,
        p_js_v:'2.4.13',p_js_t:'pro',p_ver:'1.0.29',
        p_zt:pZt,p_bd:pBd,request_host:location.origin,
        account_sdk_source_info:srcInfo};
      var parts=[];
      for(var k in q)parts.push(encodeURIComponent(k)+'='+encodeURIComponent(q[k]));
      return parts.join('&');
    }
    function errCode(j){
      if(!j)return 0;
      if(j.error_code)return j.error_code;
      if(j.data&&j.data.error_code)return j.data.error_code;
      if(j.status_code)return j.status_code;
      return 0;
    }
    var pollToken='',deadline=Date.now()+210000,confirmedPolls=0;
    var rateHits=0,netHits=0,extended=0,lastSt='';
    function backoff(base,cap,n){
      var w=Math.min(cap,base*Math.pow(2,n-1));
      if(extended<240000){var add=Math.min(w,240000-extended);
        deadline+=add;extended+=add;}
      setTimeout(poll,w);return w;}
    function poll(){
      if(window.__sodaStop)return;
      if(Date.now()>deadline){fail('timeout','');return;}
      var body='next='+encodeURIComponent('https://api.qishui.com')
        +'&need_logo=false&need_short_url=false&is_new_login=1'
        +'&is_frontier=true&token='+encodeURIComponent(pollToken);
      fetch('https://api.qishui.com/passport/web/check_qrconnect/?'
        +commonQuery(),{method:'POST',credentials:'include',
        headers:passportHeaders(true),body:body})
      .then(function(r){return r.json();})
      .then(function(j){
        var code=errCode(j);
        var data=(j&&j.data)||{};
        var st=String(data.status||'');
        if(code===2046||data.account_flow==='verify'){
          fail('2046','');return;}
        if(code===2||st==='expired'||st==='expire'||st==='timeout'){
          fail('expired','');return;}
        if(code===7){rateHits++;
          status('服务器繁忙，正在自动重试…');
          var w=backoff(15000,60000,rateHits);
          log('poll code=7 backoff='+(w/1000)+'s n='+rateHits);
          return;}
        rateHits=0;netHits=0;
        if(st&&st!==lastSt){lastSt=st;log('poll status='+st);}
        if(st==='confirmed'||st==='success'||st==='3'){
          post('confirmed',{redirect:data.redirect_url||''});
          confirmedPolls++;
          if(confirmedPolls<6)setTimeout(poll,3000);
          return;
        }
        if(st==='scanned'||st==='2')status('已扫码，请在手机上确认登录');
        setTimeout(poll,3000);
      })
      .catch(function(e){netHits++;
        var w=backoff(5000,30000,netHits);
        log('poll net err backoff='+(w/1000)+'s n='+netHits);});
    }
    function getQr(){
      var q=commonQuery()
        +'&next='+encodeURIComponent('https://api.qishui.com')
        +'&need_logo=false&need_short_url=false&is_new_login=1';
      fetch('https://api.qishui.com/passport/web/get_qrcode/?'+q,
        {method:'GET',credentials:'include',headers:passportHeaders(false)})
      .then(function(r){return r.json();})
      .then(function(j){
        var code=errCode(j);
        if(code===2046){fail('2046','');return;}
        if(!j||j.message!=='success'||!j.data||!j.data.token){
          log('get_qrcode fail code='+code);
          fail(String(code||'qr'),'获取二维码失败，请重新获取');return;}
        pollToken=j.data.token;
        var idx=j.data.qrcode_index_url||'';
        if(!idx){fail('qr','获取二维码失败，请重新获取');return;}
        post('qr',{url:idx});
        setTimeout(poll,3000);
      })
      .catch(function(e){log('get_qrcode net err');
        fail('net','网络异常，请重新获取二维码');});
    }
    function ttwid(){
      var body={aid:386088,service:'api.qishui.com',
        host:'https://api.qishui.com',unionHost:'',union:false,
        needFid:false,fid:'',migrate_priority:0};
      fetch('https://api.qishui.com/ttwid/check/',{method:'POST',
        credentials:'include',headers:{'Content-Type':'application/json'},
        body:JSON.stringify(body)})
      .then(function(r){return r.json();})
      .then(function(j){
        if(j&&j.status_code>1001){
          body.migrate_info=j.migrate_info;
          return fetch('https://api.qishui.com/ttwid/register/',
            {method:'POST',credentials:'include',
             headers:{'Content-Type':'application/json'},
             body:JSON.stringify(body)})
            .then(function(r){return r.json();})
            .then(function(j2){log('ttwid register code='
              +(j2?j2.status_code:'?'));getQr();});
        }
        log('ttwid check code='+(j?j.status_code:'?'));
        getQr();
      })
      .catch(function(e){log('ttwid net err');getQr();});
    }
    ttwid();
    })();
    """#
}

/// 隐藏 WKWebView（1px 保持 attached 让 JS 定时器跑）。
private struct SodaHiddenWebView: UIViewRepresentable {
    let model: SodaLoginModel

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController.add(
            model, name: "sodaBridge")
        let webView = WKWebView(
            frame: .zero, configuration: configuration)
        webView.navigationDelegate = model
        model.attach(webView: webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
