import CryptoKit
import Foundation
import Security

/// 一个音源的登录会话。只存“会话”本身，不存账号密码：
/// 用户名/密码只在登录那一刻用，换到的 token/session 才进 Keychain。
/// 对标安卓侧下载入队时记录的 identity：QQ 用
/// `SHA-256(accountId\nserver\nprovider-before-":lx:"\nrevision)` 作 ownerKey，
/// 非 QQ 用空串——iOS 侧同样用 accountID + server + provider + revision
/// 生成下载任务的 ownerKey（见 DownloadService），保证同一账号的任务能对上。
struct MusicSession: Codable, Equatable {
    var source: MusicSource
    var accountID: String
    var server: String?
    var provider: String?
    var revision: Int
    /// 会话凭证（cookie / token）。只进 Keychain，绝不写进日志与报告。
    var credential: String?
    var expiresAt: Date?
    /// 登录后拿到的昵称（网易 profile.nickname / QQ 昵称），仅用于设置页显示。
    var displayName: String? = nil
    /// v21：QQ 用户数据接口（DissInfo 的 enc_host_uin）要的加密账号标识，
    /// 来自 QQ 音乐扫码 Login 响应的 encryptUin。安卓 likedSongs 缺它直接报
    /// 「凭证缺少加密账号标识，请重新登录」；v20 及更早的会话没存这个字段，
    /// 解码兼容为 nil，收藏接口会提示退出后重新扫码登录。
    var qqEncryptUin: String? = nil
    /// v21：QQ Login 响应原样的 loginType（用户数据 comm 的 tmeLoginType 用）。
    /// 注意 Cookie 里的 login_type 是安卓映射后的值（与原样值不同），不能混用；
    /// 旧会话为 nil，此时从 Cookie 的 login_type 解析（v20 存的正是原样值）。
    var qqLoginType: Int? = nil
    /// v24：QQ 登录落点直存的 uin 与 musickey 原值（Login 响应字段直取，
    /// 见 LoginService.qqMusicQRLogin）。vkey（UrlGetVkey）的 authst 只从
    /// qqMusicKey 字段构造，不再从 credential 的 Cookie 串反解——v23 的
    /// 反解一旦失败（键名/格式对不上）会静默退化成无 authst 的 comm，
    /// 表现正是推荐/我喜欢正常、唯独 vkey 全候选逐文件 result=101404
    /// （V24-AUDIT A.4-1）。旧会话解码兼容为 nil，此时 vkey 不带 authst，
    /// 播放诊断会明示「authst缺失」，需退出 QQ 重新扫码登录一次补齐。
    var qqUin: String? = nil
    var qqMusicKey: String? = nil
    /// v83：酷狗凭证三件（官网登录页收割，见 KugouClient /
    /// LoginService.kugouAcceptWebLoginCookies）。credential 存
    /// 收割整串 cookie；kugouToken 直存 token 原值——网关参数
    /// 与 H5 签名只认这个直存字段，不从 credential 反解（同
    /// qqMusicKey 的 v24 教训：反解失败会静默退化）。kugouMid
    /// 是签名 key 绑定的设备 id：首登生成 MD5(UUID) 后落盘、
    /// 永不重掷（乱变会让已签地址全废）；kugouDfid 为 cookie
    /// 的 kg_dfid，无则存 "-"。旧会话解码兼容为 nil。
    var kugouToken: String? = nil
    var kugouMid: String? = nil
    var kugouDfid: String? = nil

    var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    /// v152：账号身份签名——只认「是谁、走哪条登录路」，
    /// 不认凭证值本身。咪咕 pacmtoken 等令牌在每次响应
    /// 里轮换并经 SessionStore.save 回写，若身份判定含
    /// credential 值，轮换一次就被当成换号：主页全量
    /// load 清屏重拉、重拉又轮换令牌，成自激循环（录屏
    /// 全部喜欢计数跳变/闪加载中/筛选钮翻色）。
    /// 真值表（同槽新旧会话比对）：
    /// | 变化 | 签名 | 期望 |
    /// | 同号同 provider 仅令牌轮换 | 不变 | 不发布、不重拉、不清屏 |
    /// | 同号换 provider（如酷狗网页→短信） | 变 | 作废缓存重拉（v132 教训） |
    /// | 换号 / 退出（有→无）/ 新登录（无→有） | 变 | 作废缓存重拉 |
    /// | 同号同 provider 凭证由无到有 | 变 | 能力补齐，重拉一次 |
    /// 凭证只记「有没有」、不记值；同号同 provider 的
    /// 显式重登与后台轮换在 save 层不可区分，按轮换
    /// 处理（不自动重拉，用户下拉可强制刷新）。
    var identitySignature: String {
        func present(_ value: String?) -> String {
            (value?.isEmpty == false) ? "1" : "0"
        }
        return [
            source.rawValue, accountID, provider ?? "",
            server ?? "", present(credential),
            present(kugouToken), present(qqEncryptUin),
            present(qqMusicKey),
        ].joined(separator: "|")
    }

    /// 下载任务的 ownerKey（与安卓侧算法一致）。
    var ownerKey: String {
        switch source {
        case .qq:
            let material = "\(accountID)\n\(server ?? "")\n\(provider ?? "")\n\(revision)"
            return SHA256.hex(of: material)
        case .netease:
            return ""
        case .kugou:
            return ""
        case .qishui:
            return ""
        case .kugouLite:
            return ""
        case .migu:
            return ""
        }
    }
}

/// v26（审计 §1）：聚合音乐服务器（CurrentMusic）账号会话——与音源
/// 会话是两回事：中继 ncmbind 通道先验服务器账号会话（无会话连
/// ncmbind/qr/key 都回 401「未登录」，V26 审计本机实测），安卓
/// AuthRepository 用 auth/login（账号+密码）或 auth/login/email
/// （邮箱+验证码）换 Bearer 令牌、AuthInterceptor 统一带头。令牌
/// 只存 Keychain，绝不写进日志与诊断（诊断只许报长度）。
struct ServerAccountSession: Codable, Equatable {
    /// 登录名（用户名或邮箱，仅用于设置页显示）。
    var accountID: String
    /// Bearer 令牌（auth/login 响应 LoginDto.token）。
    var token: String
    /// 昵称（LoginDto.user.nickname），仅用于设置页显示。
    var displayName: String? = nil
    /// 服务器基址（固定 cm.bileizhen.top/cm，与中继同台）。
    var server: String
}

/// 登录态存储：每个音源一份会话，整份 JSON 存在 Keychain 里。
/// Keychain 项：service = bundleID + ".session"，account = 音源 rawValue。
final class SessionStore: ObservableObject {
    static let shared = SessionStore()

    /// v152：sessions 只作「身份快照」发布——纯令牌轮换
    /// 不再触发 @Published（见 save），观察它的视图不会
    /// 因轮换整页重绘。最新凭证存 liveSessions，
    /// session(for:) 恒读最新值；sessions 里的 credential
    /// 可能是轮换前的旧值，任何取凭证处不得直读它。
    @Published private(set) var sessions: [MusicSource: MusicSession] = [:]
    private var liveSessions: [MusicSource: MusicSession] = [:]
    /// v26：服务器账号会话（与 sessions 并列，独立 Keychain 项）。
    @Published private(set) var serverAccount: ServerAccountSession?

    private let service = "com.example.juhemusic.ios.session"
    private let serverAccountService = "com.example.juhemusic.ios.serveraccount"
    private let serverAccountKey = "currentmusic"

    /// v16：sessions 字典的读写锁。v14 只把写（save/clear）改走 MainActor，但
    /// 读（session(for:)）仍被下载任务在后台线程直接读——下载进行中恰好登录
    /// 成功时，后台读字典与主线程写字典并发 = Swift Dictionary 数据竞态
    ///（与 v13 cookieJar、v14 sessions 写同类 EXC_BAD_ACCESS）。锁只串行化
    /// 字典本身的访问；@Published 通知仍按原路走 MainActor，不变。
    private let sessionsLock = NSLock()

    private init() {
        for source in MusicSource.allCases {
            if let session = loadFromKeychain(source: source) {
                sessions[source] = session
                liveSessions[source] = session
            }
        }
        serverAccount = loadServerAccountFromKeychain()
        // v140：汽水已加回（用户定版），旧「退役清理」
        // （删 qishui 会话/偏好）整段撤销——留着会在
        // 每次冷启动删掉新汽水登录态。
    }

    // MARK: - 服务器账号会话（v26）

    /// 读服务器账号会话（加锁读，与 sessions 同规矩：登录流程在
    /// 后台任务里读令牌拼 Bearer 头，与主线程写并发要串行化）。
    func currentServerAccount() -> ServerAccountSession? {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return serverAccount
    }

    /// ncmbind 请求用的 Bearer 令牌；未登录服务器账号时为 nil。
    var serverBearerToken: String? {
        currentServerAccount()?.token
    }

    func saveServerAccount(_ account: ServerAccountSession) {
        saveServerAccountToKeychain(account)
        if Thread.isMainThread {
            sessionsLock.lock()
            serverAccount = account
            sessionsLock.unlock()
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sessionsLock.lock()
                self.serverAccount = account
                self.sessionsLock.unlock()
            }
        }
    }

    func clearServerAccount() {
        deleteServerAccountFromKeychain()
        if Thread.isMainThread {
            sessionsLock.lock()
            serverAccount = nil
            sessionsLock.unlock()
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sessionsLock.lock()
                self.serverAccount = nil
                self.sessionsLock.unlock()
            }
        }
    }

    /// v152：整份会话字典的身份签名（各槽 identitySignature
    /// 按音源序拼串）。HomeView 的 sessions onChange 用它
    /// 比对新旧：签名不变 = 纯令牌轮换，不触发重拉。
    static func identitySignature(
        of sessions: [MusicSource: MusicSession]
    ) -> String {
        MusicSource.allCases.map { source in
            sessions[source]?.identitySignature
                ?? "\(source.rawValue)|-"
        }.joined(separator: ";")
    }

    func session(for source: MusicSource) -> MusicSession? {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return liveSessions[source]
    }

    func isLoggedIn(_ source: MusicSource) -> Bool {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        guard let session = liveSessions[source] else { return false }
        return !session.isExpired
    }

    func save(_ session: MusicSession) {
        // v14：sessions 是 @Published Dictionary，之前 save 由登录任务在后台线程调
        // （LoginService.qqSaveSession / neteaseFinishLogin），与主线程的读（播歌/
        // 设置页）及 clear 写竞态，且后台线程触发 @Published 是 SwiftUI 明文禁止
        // 的——与 v13 的 cookieJar 同类竞态，间歇闪退的确定候选。改动只走 MainActor，
        // Keychain 读写本身线程安全，留在原地。
        // v16：读侧（DownloadService 的下载任务在后台线程调 session(for:)）
        // 也要加锁——v14 只修了写，读一直漏着；字典读写本身再加 sessionsLock。
        saveToKeychain(session)
        // v152：先更新 liveSessions（凭证恒最新），仅身份
        // 签名变化才发布 sessions 快照。纯令牌轮换（咪咕
        // pacmtoken 每次响应回写）不发布 → 主页 onChange
        // 不触发、观察视图不重绘，轮换循环在源头断开。
        // 发布在锁外赋值：观察者回调里读 session(for:)
        // 要拿同一把锁，持锁发布会自死锁。
        let apply = { [weak self] in
            guard let self else { return }
            self.sessionsLock.lock()
            let old = self.liveSessions[session.source]
            self.liveSessions[session.source] = session
            let identityChanged =
                old?.identitySignature != session.identitySignature
            let snapshot = identityChanged ? self.liveSessions : nil
            self.sessionsLock.unlock()
            if let snapshot { self.sessions = snapshot }
        }
        if Thread.isMainThread {
            apply()
        } else {
            Task { @MainActor in apply() }
        }
    }

    func clear(_ source: MusicSource) {
        deleteFromKeychain(source: source)
        // v152：退出恒属身份变化（有→无）→ 发布新快照；
        // 本就无会话时不发布，免无谓重绘。发布同 save
        // 口径在锁外赋值。
        let apply = { [weak self] in
            guard let self else { return }
            self.sessionsLock.lock()
            let hadSession = self.liveSessions[source] != nil
            self.liveSessions[source] = nil
            let snapshot = hadSession ? self.liveSessions : nil
            self.sessionsLock.unlock()
            if let snapshot { self.sessions = snapshot }
        }
        if Thread.isMainThread {
            apply()
        } else {
            Task { @MainActor in apply() }
        }
    }

    // MARK: - Keychain

    private func saveToKeychain(_ session: MusicSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: session.source.rawValue,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private func loadFromKeychain(source: MusicSource) -> MusicSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: source.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(MusicSession.self, from: data)
    }

    private func deleteFromKeychain(source: MusicSource) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: source.rawValue,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - 服务器账号 Keychain（v26，与音源会话同写法、独立项）

    private func saveServerAccountToKeychain(_ account: ServerAccountSession) {
        guard let data = try? JSONEncoder().encode(account) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serverAccountService,
            kSecAttrAccount as String: serverAccountKey,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private func loadServerAccountFromKeychain() -> ServerAccountSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serverAccountService,
            kSecAttrAccount as String: serverAccountKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ServerAccountSession.self, from: data)
    }

    private func deleteServerAccountFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serverAccountService,
            kSecAttrAccount as String: serverAccountKey,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// v86：QQ encryptUin 按账号保险库——DissInfo（enc_host_uin）的硬前提
/// 只在扫码登录（QQ 音乐码路）的 Login 响应里出现，网页收割会话天生
/// 没有；v82 的「同账号旧会话继承」在用户先退出再网页登录时继承源已
/// 毁、尾补永久死亡（v85 设备定因）。故另设与会话槽分离的账号级存
/// 储：扫码落盘时顺手存一份（键 = uin 归一数字串），收割落盘与喜欢
/// 拉取时按 uin 回填。存 UserDefaults（JSON Data），不进 Keychain
/// 会话项——退出登录清会话槽时保险库不跟着死，这正是它存在的意义。
enum QQEncryptUinVault {
    private static let defaultsKey = "juhe.qq.encryptUinVault"

    private struct Entry: Codable {
        var encryptUin: String
        var loginType: Int?
    }

    /// uin 归一：只留数字（微信 wxuin 的 "o" 前缀等一律剥掉），
    /// 与 LoginService.qqWebUin 的取值口径一致。
    static func normalizedUin(_ raw: String) -> String {
        raw.filter { $0 >= "0" && $0 <= "9" }
    }

    private static func loadAll() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(
                forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(
                [String: Entry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func store(
        uin: String, encryptUin: String, loginType: Int?
    ) {
        let key = normalizedUin(uin)
        guard !key.isEmpty, !encryptUin.isEmpty else { return }
        var all = loadAll()
        all[key] = Entry(
            encryptUin: encryptUin, loginType: loginType)
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    static func entry(
        forUin uin: String
    ) -> (encryptUin: String, loginType: Int?)? {
        let key = normalizedUin(uin)
        guard !key.isEmpty, let entry = loadAll()[key],
              !entry.encryptUin.isEmpty else { return nil }
        return (entry.encryptUin, entry.loginType)
    }

    static func encryptUin(forUin uin: String) -> String? {
        entry(forUin: uin)?.encryptUin
    }
}

/// 小工具：SHA-256 十六进制摘要（CryptoKit，iOS 13+ 系统库）。
enum SHA256 {
    static func hex(of string: String) -> String {
        guard let data = string.data(using: .utf8) else { return "" }
        return CryptoKit.SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
