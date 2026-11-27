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

    var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    /// 下载任务的 ownerKey（与安卓侧算法一致）。
    var ownerKey: String {
        switch source {
        case .qq:
            let material = "\(accountID)\n\(server ?? "")\n\(provider ?? "")\n\(revision)"
            return SHA256.hex(of: material)
        case .netease:
            return ""
        }
    }
}

/// 登录态存储：每个音源一份会话，整份 JSON 存在 Keychain 里。
/// Keychain 项：service = bundleID + ".session"，account = 音源 rawValue。
final class SessionStore: ObservableObject {
    static let shared = SessionStore()

    @Published private(set) var sessions: [MusicSource: MusicSession] = [:]

    private let service = "com.example.juhemusic.ios.session"

    private init() {
        for source in MusicSource.allCases {
            if let session = loadFromKeychain(source: source) {
                sessions[source] = session
            }
        }
    }

    func session(for source: MusicSource) -> MusicSession? {
        sessions[source]
    }

    func isLoggedIn(_ source: MusicSource) -> Bool {
        guard let session = sessions[source] else { return false }
        return !session.isExpired
    }

    func save(_ session: MusicSession) {
        // v14：sessions 是 @Published Dictionary，之前 save 由登录任务在后台线程调
        // （LoginService.qqSaveSession / neteaseFinishLogin），与主线程的读（播歌/
        // 设置页）及 clear 写竞态，且后台线程触发 @Published 是 SwiftUI 明文禁止
        // 的——与 v13 的 cookieJar 同类竞态，间歇闪退的确定候选。改动只走 MainActor，
        // Keychain 读写本身线程安全，留在原地。
        saveToKeychain(session)
        if Thread.isMainThread {
            sessions[session.source] = session
        } else {
            Task { @MainActor [weak self] in self?.sessions[session.source] = session }
        }
    }

    func clear(_ source: MusicSource) {
        deleteFromKeychain(source: source)
        if Thread.isMainThread {
            sessions[source] = nil
        } else {
            Task { @MainActor [weak self] in self?.sessions[source] = nil }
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
