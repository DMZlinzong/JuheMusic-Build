import SwiftUI

/// 设置页。顶部第一行就是版本号（与安卓手机版一致的规矩：
/// 版本号行放在设置页顶部，一眼能看到；计数独立：iOS 版从 v1 开始数）。
struct SettingsView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @StateObject private var loginService = LoginService.shared
    @State private var showLoginSheet = false
    @State private var loginSource: MusicSource = .qq
    @State private var cacheSizeText = ""
    @State private var cacheCleared = false
    @State private var deviceIDRegenerated = false

    var body: some View {
        NavigationStack {
            List {
                // 版本号（顶部第一行，只读）。
                Section {
                    HStack {
                        Text("iOS 版 v25")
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
                    Text("聚合音乐 iOS 版 v25：QQ 播放修复搜索来源歌曲——真 songmid 在条目的 mid 字段里此前没人读、数字 id 被当成 songmid 拼进文件名与取址参数，逐首 101404，现按安卓同款取数链改正（qq_mid/mid/songmid/song_mid/track_mid，先查嵌套对象再查顶层）；authst 经审计定版无误（157 长的 musickey 就是安卓在用的值，84 长的那个是登录请求令牌，不可比）；QQ 我喜欢分页改服务端 hasmore 续页规则（此前拿解析后的 99 首比页长、第一页就误停，服务端共 1125 首）；QQ 推荐歌单解包补两级下钻（值在 Playlist.basic 里，此前停在壳层读不到、恒报 0 个）；网易登录主路换中继代办 ncmbind（安卓日常能登的通道，服务器以既有身份代办扫码），PC/EAPI 与网页端降为兜底，8821 原文与 -462 验证页地址的呈现保留；网易其余读路全部脱离中继改官方 EAPI 直连（搜索、推荐歌单列表、每日推荐、我喜欢、歌词、带会话取址）——中继数据库故障、全部 ncm 路由返回 500；网易歌单拉空提示挪到推荐歌单分区正下方就地显示。此前 v24：QQ 取址凭证改登录落点直存字段（authst 只从直存 musickey 构造、不再从 Cookie 串反解——反解失败会静默变匿名，是全候选 result=101404 的头号嫌疑），播放诊断分开打印 authst 有无（仅长度）/songmid/mediaMid 及来源，authst 缺失会明示（旧会话需退出 QQ 重新扫码一次补齐字段）；网易登录顺序对调回 PC/EAPI 主路、网页端补齐真实网页流形状（type=1、noCheckToken、二维码带 chainId）降为兜底，轮询改读全响应体——-462 带验证页地址时写进状态文案供打开完成验证，8821 显示服务端原文并停轮询不再无限转圈；网易推荐歌单详情改官方 EAPI 游客直连（不再经需登录的中继），拉空时首页给出可见提示不再静默。此前 v23：QQ 播放定版——根因是歌单歌曲的 mediaMid 藏在 file 对象里没解析出来、文件名把 songmid 拼了两遍，现按安卓同款解析并改候选循环取址（逐候选看 result/purl 并探测），诊断带文件名与 purl 长；网易无登录播放改官方 EAPI 匿名直连（免费歌可播，不再误报「登录已过期」），VIP/无版权与网络错误在诊断里分开写明；QQ 我喜欢改分页拉全（不再截断在 99 首）；QQ 歌词补齐安卓同款参数与 UA；首页改双平台聚合（上部每日推荐+推荐歌单、下部收藏歌曲，逐项标来源，未登录平台显示占位行）；网易登录新增网页端（WEAPI）主路——扫码提示不再是 PC 端，PC/EAPI 保留兜底，扫码页明示当前路径并记录每轮轮询码序。此前 v22：修复两个音源都无法播放——QQ 取址改安卓 songUrl 同款（comm 带 authst 凭证，此前按匿名返回空地址）、共享层 http 地址统一升 https（网易 CDN 默认 http 被 ATS 静默拦截）、播放错误不再静默吞掉（取址与播放器错误都写进播放页底部诊断行）；播放页与歌单页按网易云官方样式改版（封面虚化背景、同步歌词、音质标签、红色播放全部）。此前 v21：修复 QQ 登录后每日推荐与收藏歌单（我喜欢）不加载——审计发现这两个功能此前在 iOS 上根本没实现（QQ 推荐直接抛错走本地兜底、收藏歌单无任何请求），且登录时把 DissInfo 必需的 encryptUin 丢了；现按安卓同款实现 RecommendFeed 每日推荐 + DissInfo（dirid 201）我喜欢，会话 Cookie 改安卓 qqAuthCookieHeader 同款拼法（login_type 映射/wxuin/创建时间），登录后首页自动重拉，逐项成败（含服务端 code）显示在首页推荐区底部小字；v20 及更早的旧会话缺 encryptUin，需退出 QQ 重新扫码登录一次。此前 v20：QQ 扫码授权改容错提取——真机证实 cookies 推送以 commConf 结构下发、不是经典 cookies 形状，现递归提取藏在任意嵌套里的 qqmusic_uin/qqmusic_key（含属性对象的 value 字段），提取过程（键路径/候选/结果）显示在扫码页；此前 v19：QQ 音乐扫码加推送诊断（订阅与每条 MQTT 推送的 type/payload 摘要直接显示在扫码页）、修正 MQTT v5 属性解析跳表、payload 带完整 cookies 时直接认账，定位并绕开扫码确认后卡在“已扫码”；扫码按 MQTT v5 用户属性 type 分流（cookies 授权、scanned 已扫码、loginFailed 授权失败回落、canceled/timeout 换码、无 type 忽略）；搜索框加“取消”按钮（点开搜索后可退出）；修闪退根因（MQTT 报文解析器 ByteReader 下标改 startIndex 相对）；QQ音乐、网易云搜索与播放，推荐，歌词同步，下载三选一，打开 App 继续上次播放；登录只走本机 App 确认（二维码存相册，在对应 App 的扫一扫里从相册选图确认）。QQ 音乐扫码按安卓原样重试连接、失败原因直接显示；底部改手动切换导航栏（不再用系统悬浮 tab bar），播放条与导航栏都做成液态玻璃。")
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
