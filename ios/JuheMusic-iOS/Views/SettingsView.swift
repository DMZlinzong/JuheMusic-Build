import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var loginService = LoginService.shared
    /// v28：汽水过期标记的观察对象（换证失败/登录失效码时由
    /// QishuiClient 置位，汽水登录行据此明示过期，见下方）。
    @StateObject private var qishuiClient = QishuiClient.shared
    @State private var showLoginSheet = false
    @State private var loginSource: MusicSource = .qq
    /// v26：服务器账号登录页开关（与扫码页共用 ServerAccountLoginView）。
    @State private var showServerLogin = false
    @State private var cacheSizeText = ""
    @State private var cacheCleared = false
    @State private var deviceIDRegenerated = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v33")
                            .font(.headline)
                        Spacer()
                        Text("JuheMusic iOS")
                            .foregroundStyle(.secondary)
                    }
                    Text("iOS 版独立计数，从 v1 开始；与安卓手机版的 v6、车机版的 v12 各数各的。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("音乐账号") {
                    ForEach(MusicSource.allCases) { source in
                        HStack {
                            Text(source.displayName)
                            Spacer()
                            if let session = sessionStore.session(for: source),
                               sessionStore.isLoggedIn(source) {
                                Text(session.displayName ?? session.accountID)
                                    .foregroundStyle(.secondary)
                                Button("退出") {
                                    sessionStore.clear(source)
                                }
                                .buttonStyle(.borderless)
                            } else {
                                Button("登录") {
                                    loginSource = source
                                    showLoginSheet = true
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    // v28（审计风险 3）：汽水 ticket 无续期机制（安卓同
                    // 缺陷）——换证失败或服务端判失效时，登录行这里明示
                    // 过期并给重新扫码入口，绝不静默装没登录。
                    if qishuiClient.ticketExpired,
                       sessionStore.session(for: .qishui) != nil {
                        HStack {
                            Text("汽水音乐登录已过期，请重新扫码")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("重新扫码") {
                                loginSource = .qishui
                                showLoginSheet = true
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Text("登录后下载与播放走你自己的账号会话；登录只走本机 App 确认，不存密码。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("更换网易设备标识") {
                        loginService.regenerateNeteaseDeviceID()
                        deviceIDRegenerated = true
                    }
                    Text("网易登录反复报风控时点这个换个新身份再试，下次扫码即用新标识。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if deviceIDRegenerated {
                        Text("已更换，下次扫码登录即用新标识。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // v26（审计 §1）：聚合音乐服务器账号——网易扫码走
                // 中继代办（ncmbind）时，中继先验这个账号的会话，
                // 没登录时 qr/key 直接 401「未登录」。凭据只在登录
                // 页由用户本人输入，只换令牌存 Keychain，不存密码。
                Section("服务器账号") {
                    if let account = sessionStore.serverAccount {
                        HStack {
                            Text("聚合音乐服务器")
                            Spacer()
                            Text(account.displayName ?? account.accountID)
                                .foregroundStyle(.secondary)
                            Button("退出") {
                                sessionStore.clearServerAccount()
                            }
                            .buttonStyle(.borderless)
                        }
                    } else {
                        Button("登录服务器账号") {
                            showServerLogin = true
                        }
                        .buttonStyle(.borderless)
                    }
                    Text("就是安卓版里登录的那个聚合音乐账号；网易扫码登录走中继代办时需要先登录它。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("播放缓存") {
                    HStack {
                        Text("缓存大小")
                        Spacer()
                        Text(cacheSizeText)
                            .foregroundStyle(.secondary)
                    }
                    Button("清除播放缓存") {
                        clearCache()
                    }
                    if cacheCleared {
                        Text("已清除")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("关于") {
                    Text("聚合音乐 iOS 版 v33：网易新增官网页登录（用户拍板的新路）——扫码构造各路被 8821 终局后不再硬磕，登录页第一入口改「用官网登录页登录」：内嵌网易官网真实登录页（桌面版页面），在官网里用它自己的扫码/验证流程登完，App 只收割登录结果的 cookie 凭证并入持久罐、经 account/get 校验后按扫码 803 成功同一套落盘，收藏/歌单/播放随之解锁；App 全程不碰网页里输入的账号、密码、验证码，成败都写进登录页路径记录；原扫码各路保留在下面作备选。此前 v32：修三处真机实证的毛病——①切歌假象：点歌/切歌时取址失败（比如网易未登录的 VIP 歌）旧实现只把标题换成新歌、旧歌的声音还在继续放，进度照走、图标还显示暂停，看着像切了其实没切；现取址失败立即停掉旧歌、进度归零、图标回到播放态，失败原因（含服务端 code）直接显示在播放页标题下方，不再埋在底部小字；连点切歌时慢的那次取址不许覆盖新的，歌词也按当前歌校验归属。②歌词乱码：每首网易歌都显示同一句带 \n 与 \"}} 尾巴的残片重复十几行 — 定因是歌词提取先嗅原文里有没有时间标签，网易返回的 JSON 里歌词字段自带时间标签，整包 JSON 被当成歌词文本解析；现改为先按 JSON 结构正经解码取词，是 JSON 就绝不回退原文，切歌与取址失败时歌词立即清空显示「暂无歌词」。③搜索结果同 id 重复条目去重（重复行身份会让列表标记重叠错乱）。另：网易 Cookie 罐经实测复核 — 搜索/歌词/取址/取码四个官方端点的响应都只下发一枚 NMTID、带上后就不再下发，罐内 1 枚即该通道的满罐状态（安卓同面同样如此），不是解析或接线问题，「靠搜索养罐」在原理上长不出更多。此前 v31：修播放页适配——从搜索点歌进播放页后歌词行左右被屏幕切掉、上一曲/下一曲各悬出半个：定因是歌词区懒惰栈（LazyVStack）按长歌词行的单行理想宽度定宽，把整个内容列撑宽过屏幕后居中对称溢出；歌词栈改普通 VStack、歌词行与底部诊断长文本都强制在列宽内换行，封面/进度/控制行全部收回屏宽（播放页全 App 只有一个、与入口无关）；搜索按安卓版重排——三平台同时搜、按平台分组同屏（顺序 网易云→QQ音乐→汽水），顶部「已加载 N 首」+「播放搜索结果」（按展示顺序合并为队列播放），每组带「播放本列」（只以该组为队列），点行以所在组为队列从该首播，单源失败只在该组显示失败小字、不拖垮整页，原单音源分段切换器删除；命中已加载收藏数据的歌标红心「已收藏」纯显示（iOS 无收藏切换接口，不做假按钮）；宽屏三栏并排、竖屏上下堆叠。此前 v30：推荐浮窗按安卓版重排——按平台分栏（网易云、QQ音乐各一栏，汽水无推荐不出现），每栏平台名打头，栏内依次「每日推荐 查看全部 ›」（预览 4 首）和「推荐歌单 查看全部 ›」（预览 4 张卡），宽屏两栏并排、竖屏上下堆叠，未登录平台显示占位行不整栏消失；修汽水歌单拉取失败——对照安卓真实现定因：歌单详情的 body 里 type 应是整数 1，此前误发了字符串 \"account\"（那是安卓内部选签名策略的路由标签、从不进 body），首游标应为空串、owner_id 应无条件带，我的歌单 body 的 count 与首游标一并对齐安卓；签名方式经逐项核对与安卓一致（账号歌单本就签名），不是失败原因；汽水接口失败时不再只报「拉取失败」，会带上 HTTP 状态与服务端原文摘要显示在提示里。此前 v29：网易登录改纯直连、绕过聚合音乐服务器——V29 审计定版：安卓的 ncmbind 是网关本地路由名，登录本就由设备直连官方 EAPI 完成，服务器只在登录之后收一份凭证同步备份、从不下发会话（v25/v26 把方向读反了）；两边构造唯一可关差距是 Cookie 罐温度：新增网易专用持久罐（与设备标识同存 Keychain、全 App 生命周期），登录与全部网易请求（游客/带会话 EAPI、取址、WEAPI）共用一份、每发响应并入 Set-Cookie、开始登录不再清空（QQ 罐独立分开）；登录自动主路改回直连 PC/EAPI 并删掉 v26 的服务器账号令牌前置门，中继与网页端降为扫码页手动次选（中继需令牌时才亮服务器账号入口）；803 缺 profile 时以 WEB 编码补调 account/get 再落盘；扫码页路径记录追加取码时罐内 cookie 名（只记名、绝不记值）与每轮轮询新增的 cookie 名，罐热罐冷截图可辨。测试讲究：先关 VPN、与能登上的安卓设备同一网络，装好先正常用几分钟（首页/搜索/点歌单）把罐养热，再去扫码。此前 v28：新增汽水音乐（第三个音源）——登录走抖音 App 扫码确认授权（抖音开放平台 OAuth 码 + bd-ticket-guard 凭证：EC 密钥对与证书请求在本机按安卓同款 DER 构造生成、带自检，凭证只在登录成功时存 Keychain）；搜索、播放（签名取址 + 域名白名单校验）、歌词（lrc 直用、krc 转行级）、我喜欢全部接通；汽水歌单接口留在客户端但不进首页。首页再调整（用户同日追加）：每日推荐/推荐歌单从正文撤出、收进英雄区「推荐」按钮的浮窗；收藏歌曲改三平台按收藏时间交错合并的单一列表（对标安卓 FavoriteTime，新收藏在前，拿不到时间的按该平台列表顺序兜底）；「收藏歌单」分区整个取消；首页收藏列表与歌单页新增「定位正在播放」按钮（滚动到当前曲并短暂高亮，不在列表时给小字提示）；英雄区分项计数变三平台。汽水票据无续期（安卓同缺陷），失效时设置页登录行与首页诊断都会明示「登录已过期，请重新扫码」，不静默失败。此前 v27：首页按安卓版排列重构（用户要求）——搜索框下先是副标题与「全部喜欢」英雄区（YOUR FAVORITES 小标签、收藏总数、网易云/QQ音乐双平台分项，动作行：播放全部播合并收藏、搜索聚焦既有搜索框、推荐滚到每日推荐区），收藏歌曲从芯片行改成首页直列（前 20 首：封面、标题、歌手·平台、红心收藏态，点行以合并收藏为队列从该首播，「全部 >」仍打开完整收藏页，未登录平台的占位行保留），其下依次每日推荐、推荐歌单、收藏歌单，诊断行仍在最底部；数据线（HomeViewModel/RecommendationsService）未动，只改呈现。此前 v26：新增聚合音乐服务器账号登录（账号+密码 / 邮箱+验证码两种方式，含两步验证与安全问题挑战，令牌只存 Keychain）——网易扫码的中继代办通道（ncmbind）先验服务器账号会话，此前 iOS 裸调被中继 401「未登录」挡下、又静默回落到被网易 8821 裁决的自造路径；现 ncmbind 全部请求带 Bearer 令牌，没登录服务器账号时扫码页明示「需先登录服务器账号」并给登录入口、不再静默回落，PC 端/网页端降为扫码页上的手动次选；扫码页新增「路径记录」（逐路记取 key/轮询的 HTTP 状态与服务端原文摘要，换路不覆盖）；修首页推荐/歌单区冻在加载态（HomeViewModel 没转发 RecommendationsService 的变更通知，数据回来视图不重绘、须点一下搜索才出来）；网易推荐歌单改透传会话（该接口游客按设计回 301 要登录），未登录时显示「登录网易云后显示」占位、不再报失败；首页新增「收藏歌单」区（在推荐歌单与收藏歌曲之间）：QQ 走收藏专用口 PlaylistFavRead（encryptUin），网易复用 /api/user/playlist 响应按 subscribed 过滤，逐项标来源、点击复用现有歌单打开链路。此前 v25：QQ 播放修复搜索来源歌曲——真 songmid 在条目的 mid 字段里此前没人读、数字 id 被当成 songmid 拼进文件名与取址参数，逐首 101404，现按安卓同款取数链改正（qq_mid/mid/songmid/song_mid/track_mid，先查嵌套对象再查顶层）；authst 经审计定版无误（157 长的 musickey 就是安卓在用的值，84 长的那个是登录请求令牌，不可比）；QQ 我喜欢分页改服务端 hasmore 续页规则（此前拿解析后的 99 首比页长、第一页就误停，服务端共 1125 首）；QQ 推荐歌单解包补两级下钻（值在 Playlist.basic 里，此前停在壳层读不到、恒报 0 个）；网易登录主路换中继代办 ncmbind（安卓日常能登的通道，服务器以既有身份代办扫码），PC/EAPI 与网页端降为兜底，8821 原文与 -462 验证页地址的呈现保留；网易其余读路全部脱离中继改官方 EAPI 直连（搜索、推荐歌单列表、每日推荐、我喜欢、歌词、带会话取址）——中继数据库故障、全部 ncm 路由返回 500；网易歌单拉空提示挪到推荐歌单分区正下方就地显示。此前 v24：QQ 取址凭证改登录落点直存字段（authst 只从直存 musickey 构造、不再从 Cookie 串反解——反解失败会静默变匿名，是全候选 result=101404 的头号嫌疑），播放诊断分开打印 authst 有无（仅长度）/songmid/mediaMid 及来源，authst 缺失会明示（旧会话需退出 QQ 重新扫码一次补齐字段）；网易登录顺序对调回 PC/EAPI 主路、网页端补齐真实网页流形状（type=1、noCheckToken、二维码带 chainId）降为兜底，轮询改读全响应体——-462 带验证页地址时写进状态文案供打开完成验证，8821 显示服务端原文并停轮询不再无限转圈；网易推荐歌单详情改官方 EAPI 游客直连（不再经需登录的中继），拉空时首页给出可见提示不再静默。此前 v23：QQ 播放定版——根因是歌单歌曲的 mediaMid 藏在 file 对象里没解析出来、文件名把 songmid 拼了两遍，现按安卓同款解析并改候选循环取址（逐候选看 result/purl 并探测），诊断带文件名与 purl 长；网易无登录播放改官方 EAPI 匿名直连（免费歌可播，不再误报「登录已过期」），VIP/无版权与网络错误在诊断里分开写明；QQ 我喜欢改分页拉全（不再截断在 99 首）；QQ 歌词补齐安卓同款参数与 UA；首页改双平台聚合（上部每日推荐+推荐歌单、下部收藏歌曲，逐项标来源，未登录平台显示占位行）；网易登录新增网页端（WEAPI）主路——扫码提示不再是 PC 端，PC/EAPI 保留兜底，扫码页明示当前路径并记录每轮轮询码序。此前 v22：修复两个音源都无法播放——QQ 取址改安卓 songUrl 同款（comm 带 authst 凭证，此前按匿名返回空地址）、共享层 http 地址统一升 https（网易 CDN 默认 http 被 ATS 静默拦截）、播放错误不再静默吞掉（取址与播放器错误都写进播放页底部诊断行）；播放页与歌单页按网易云官方样式改版（封面虚化背景、同步歌词、音质标签、红色播放全部）。此前 v21：修复 QQ 登录后每日推荐与收藏歌单（我喜欢）不加载——审计发现这两个功能此前在 iOS 上根本没实现（QQ 推荐直接抛错走本地兜底、收藏歌单无任何请求），且登录时把 DissInfo 必需的 encryptUin 丢了；现按安卓同款实现 RecommendFeed 每日推荐 + DissInfo（dirid 201）我喜欢，会话 Cookie 改安卓 qqAuthCookieHeader 同款拼法（login_type 映射/wxuin/创建时间），登录后首页自动重拉，逐项成败（含服务端 code）显示在首页推荐区底部小字；v20 及更早的旧会话缺 encryptUin，需退出 QQ 重新扫码登录一次。此前 v20：QQ 扫码授权改容错提取——真机证实 cookies 推送以 commConf 结构下发、不是经典 cookies 形状，现递归提取藏在任意嵌套里的 qqmusic_uin/qqmusic_key（含属性对象的 value 字段），提取过程（键路径/候选/结果）显示在扫码页；此前 v19：QQ 音乐扫码加推送诊断（订阅与每条 MQTT 推送的 type/payload 摘要直接显示在扫码页）、修正 MQTT v5 属性解析跳表、payload 带完整 cookies 时直接认账，定位并绕开扫码确认后卡在“已扫码”；扫码按 MQTT v5 用户属性 type 分流（cookies 授权、scanned 已扫码、loginFailed 授权失败回落、canceled/timeout 换码、无 type 忽略）；搜索框加“取消”按钮（点开搜索后可退出）；修闪退根因（MQTT 报文解析器 ByteReader 下标改 startIndex 相对）；QQ音乐、网易云搜索与播放，推荐，歌词同步，下载三选一，打开 App 继续上次播放；登录只走本机 App 确认（二维码存相册，在对应 App 的扫一扫里从相册选图确认）。QQ 音乐扫码按安卓原样重试连接、失败原因直接显示；底部改手动切换导航栏（不再用系统悬浮 tab bar），播放条与导航栏都做成液态玻璃。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("不含：方向盘切歌、开机自动播放、车机 HUD——这些是安卓/车机专属，iOS 没有。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .task { updateCacheSize() }
            .onAppear { updateCacheSize() }
            .sheet(isPresented: $showLoginSheet, onDismiss: {
                loginService.cancel()
            }) {
                QRLoginView(loginService: loginService)
                    .onAppear { loginService.startLogin(source: loginSource) }
            }
            .sheet(isPresented: $showServerLogin) {
                ServerAccountLoginView()
            }
        }
    }

    private func updateCacheSize() {
        let url = PlaybackCache.shared.directory
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        let total = urls.reduce(Int64(0)) { sum, fileURL in
            sum + FileSizeHelper.size(of: fileURL)
        }
        cacheSizeText = total < 1024 * 1024
            ? String(format: "%.1f KB", Double(total) / 1024)
            : String(format: "%.1f MB", Double(total) / (1024 * 1024))
    }

    private func clearCache() {
        let url = PlaybackCache.shared.directory
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for fileURL in urls {
            try? FileManager.default.removeItem(at: fileURL)
        }
        cacheCleared = true
        updateCacheSize()
    }
}

/// v26（审计 §1）：聚合音乐服务器账号登录页。两种方式与安卓
/// AuthRepository 同构：账号+密码（auth/login）、邮箱+验证码
/// （auth/login/email/code 发码 + auth/login/email 登录）；账号
/// 开了两步验证 / 安全问题时，按服务端下发的 challengeToken
/// 继续完成（auth/2fa/login / auth/security-question/login）。
/// 密码与验证码只在输入框和请求里出现，不落盘、不进日志；
/// 成功后只存令牌（Keychain）。设置页与网易扫码页共用本页。
struct ServerAccountLoginView: View {
    @StateObject private var service = ServerAccountService()
    @ObservedObject private var sessionStore = SessionStore.shared
    @Environment(\.dismiss) private var dismiss
    /// 0 = 账号密码，1 = 邮箱验证码。
    @State private var mode = 0
    @State private var username = ""
    @State private var password = ""
    @State private var email = ""
    @State private var emailCode = ""
    @State private var challengeInput = ""
    @State private var outcomeMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if let account = sessionStore.serverAccount {
                    Section {
                        HStack {
                            Text("已登录")
                            Spacer()
                            Text(account.displayName ?? account.accountID)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let challenge = service.pendingChallenge {
                    Section(challenge.isTwoFactor ? "两步验证" : "安全问题验证") {
                        if !challenge.isTwoFactor, let question = challenge.question {
                            Text(question)
                                .font(.subheadline)
                        }
                        SecureField(
                            challenge.isTwoFactor ? "两步验证码" : "安全问题答案",
                            text: $challengeInput
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        Button("完成验证") {
                            Task { handle(await service.verifyChallenge(input: challengeInput)) }
                        }
                        .disabled(service.isBusy)
                    }
                } else {
                    Section {
                        Picker("登录方式", selection: $mode) {
                            Text("账号密码").tag(0)
                            Text("邮箱验证码").tag(1)
                        }
                        .pickerStyle(.segmented)
                    }
                    if mode == 0 {
                        Section {
                            TextField("用户名", text: $username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            SecureField("密码", text: $password)
                            Button("登录") {
                                Task {
                                    handle(await service.login(
                                        username: username, password: password
                                    ))
                                }
                            }
                            .disabled(service.isBusy)
                        }
                    } else {
                        Section {
                            TextField("邮箱", text: $email)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.emailAddress)
                            HStack {
                                TextField("验证码", text: $emailCode)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                Button("发送验证码") {
                                    Task { await service.sendEmailCode(email: email) }
                                }
                                .buttonStyle(.borderless)
                                .disabled(service.isBusy)
                            }
                            Button("登录") {
                                Task {
                                    handle(await service.loginWithEmail(
                                        email: email, code: emailCode
                                    ))
                                }
                            }
                            .disabled(service.isBusy)
                        }
                    }
                }
                if service.isBusy {
                    Section {
                        ProgressView("请稍候…")
                    }
                }
                if let message = outcomeMessage ?? service.statusMessage {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Text("这是聚合音乐自己的服务器账号（安卓版里登录的那个），不是网易/QQ 账号；密码只在本次请求里用，不保存、不记录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("服务器账号登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func handle(_ outcome: ServerLoginOutcome) {
        switch outcome {
        case .signedIn:
            outcomeMessage = "登录成功"
            dismiss()
        case .challenge:
            outcomeMessage = "账号开启了二次验证，请完成下面一步"
        case .failure(let message):
            outcomeMessage = message
        }
    }
}
