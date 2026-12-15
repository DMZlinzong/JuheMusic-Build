import Foundation
import CryptoKit

/// 音源错误。对标安卓侧的异常语义：
/// - `audioUnavailable` / `notFound` / `noURLReturned`：安卓侧这些异常的 message
///   为 null，对话框只能显示兜底文案“下载失败，请重试”；iOS 侧同样映射到这句，
///   但内部保留真实错误类型供诊断（见 `displayMessage` 与 `diagnosticDescription`）。
enum SourceError: LocalizedError, Equatable {
    /// 音源配置未填（见 SourceConfiguration 的注释）。
    case notConfigured(String)
    /// 音频不可用（对标安卓 AudioUnavailable，message 为 null）。
    case audioUnavailable
    case notFound
    case unauthorized
    case httpStatus(Int)
    case invalidResponse
    /// 取到了响应，但里面没有可用的播放地址（对标安卓 url 为空抛出的 ApiException）。
    case noURLReturned
    case network(Error)

    static func == (lhs: SourceError, rhs: SourceError) -> Bool {
        switch (lhs, rhs) {
        case (.notConfigured(let a), .notConfigured(let b)): return a == b
        case (.audioUnavailable, .audioUnavailable),
             (.notFound, .notFound),
             (.unauthorized, .unauthorized),
             (.invalidResponse, .invalidResponse),
             (.noURLReturned, .noURLReturned): return true
        case (.httpStatus(let a), .httpStatus(let b)): return a == b
        case (.network, .network): return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured(let what): return "音源未配置：\(what)"
        case .audioUnavailable: return "该歌曲暂无可播放音频"
        case .notFound: return "未找到该歌曲"
        case .unauthorized: return "登录已过期，请重新登录"
        case .httpStatus(let code): return "服务器返回 \(code)"
        case .invalidResponse: return "服务器返回了无法解析的数据"
        case .noURLReturned: return "未取到播放地址"
        case .network(let error): return error.localizedDescription
        }
    }

    /// 显示给用户的文案。无 message 的错误只显示兜底句（与安卓侧一致）。
    var displayMessage: String {
        switch self {
        case .audioUnavailable, .notFound, .noURLReturned:
            return "下载失败，请重试"
        case .unauthorized:
            return "登录已过期，请重新登录"
        case .httpStatus(let code):
            return "下载服务器返回 \(code)，请重试"
        case .notConfigured(let what):
            return what
        default:
            return errorDescription ?? "下载失败，请重试"
        }
    }

    /// 诊断用文本（写日志 / 下载诊断文件用，不含任何账号与 token）。
    var diagnosticDescription: String {
        "[\(String(describing: type(of: self)))] \(errorDescription ?? "无错误信息")"
    }
}

/// 音源请求配置：所有上游地址集中在一处。
///
/// 已核实（安卓 smali，见 README §音源请求核对清单）：
/// - 网易走开发者自己的中继：`https://api.bileizhen.top/api/netease`，
///   路径 `ncm/song/url`（NeteaseGateway.smali 里按此前缀分流；
///   同组还有 ncm/mv/url、ncm/video/url、ncm/song/cloud/download）。
/// - QQ 路径 `song/url`、`song/url/v1`（QqMusicRepository.smali、
///   QqDirectMusicClient$call$2.smali）；QQ 歌词
///   `https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg`。
/// - 请求统一带 `level` 参数（auto / standard / exhigh），AUTO 即“自动最高”。
///
/// 待首次联调时核对（已在代码里标出）：NetEase 与 QQ 的 `level` 之外
/// 具体查询参数名、QQ 解析响应的 JSON 字段。核对方法见 README。
struct SourceConfiguration {
    /// 网易中继根地址（安卓侧 NeteaseGateway 的上游）。
    var neteaseRelayBaseURL: URL
    /// QQ 上游根地址。
    var qqBaseURL: URL
    /// QQ 歌词接口。
    var qqLyricURL: URL

    static let `default` = SourceConfiguration(
        // v2 已核实：安卓侧真正的中继是 cm.bileizhen.top/cm/（CurrentMusicServer）。
        // v1 写的 api.bileizhen.top/api/netease 是错的，实测返回“API 接口不存在”。
        neteaseRelayBaseURL: URL(string: "https://cm.bileizhen.top/cm")!,
        qqBaseURL: URL(string: "https://c.y.qq.com")!,
        qqLyricURL: URL(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
    )
}

/// v59：单槽喜欢取数的收敛对账信息——homeFeed / likedOnlyFeed
/// 回带给 RecommendationsService 驱动收敛重试（任务一）：
/// fetched = 本次该槽实拉条数（网易为 liked 本体、不含云盘）；
/// authority = 权威计数（QQ 网页口服务端总数 totalsong / 网易


/// ID 集短哈希（序无关，排序后拼接再哈希）；at = 取数完成时刻
/// （调用方按取数起点过滤，只认本程写下的状态）。
struct LikedSlotStatus {
    var fetched: Int
    var authority: Int?
    var idHash: String
    var at: Date
}

/// 音源协议：搜索、取播放地址、取歌词、取推荐。
/// 实现（DefaultMusicSourceAPI）只依赖 URLSession，不依赖任何私有 SDK。
protocol MusicSourceAPI {
    func search(keyword: String, source: MusicSource) async throws -> [Song]
    /// v113（V99-SPEC 1）：搜索全量——按各平台翻页机制拉到
    /// 尽头（搜索格展开用）。协议扩展给默认实现（退回
    /// search 单页），DefaultMusicSourceAPI 逐平台真翻页。
    func searchAll(keyword: String, source: MusicSource) async throws -> [Song]
    func resolveURL(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?
    ) async throws -> AudioSource
    func fetchLyrics(song: Song) async throws -> String
    func recommendations(
        source: MusicSource, session: MusicSession?
    ) async throws -> [RecommendationSection]
    /// v21：QQ 登录用户的个人数据区（每日推荐 + 我喜欢），按安卓
    /// QqDirectMusicClient.dailySongs / likedSongs 同款请求。不抛错：
    /// 每一项的成败与服务端 code 都写进 diagnostic，供首页诊断小字显示。
    func qqUserSections(
        session: MusicSession
    ) async -> (sections: [RecommendationSection], diagnostic: String)
    /// v23（工作流 D）：双平台聚合首页——每日推荐 + 推荐歌单 + 收藏歌曲，
    /// 每项带来源；需登录而未登录的平台给占位行。不抛错，逐项诊断带回。
    /// v57：onLiked 先行回调——喜欢相关槽（QQ 喜欢 / 网易资料库 +

    /// 回调一次（收藏先行发布，见 V57-NOTES），最终返回值不变。
    /// v89：喜欢槽扩为四槽（+ 酷狗 kgLiked）。
    func homeFeed(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?,
        onLiked: ((RecommendationSection, [String]) -> Void)?
    ) async -> (sections: [RecommendationSection], diagnostic: String,
                slotStatus: [String: LikedSlotStatus])
    /// v43（ITEM W2）：前台重验专用——只拉四平台喜欢槽，组装新的
    /// 「收藏歌曲」分区（云盘不重拉，调用方传上次快照并入网易列）；
    /// 任一已登录槽失败且无上次好数据时 anySuccess=false。
    /// v57：onlySlot 非空时只拉该槽（"qq"/"ne"/"kg"），其余槽用
    /// carried 里调用方给的当前已发布列原样组装（网易列为 liked
    /// 本体、云盘仍走 cloudSongs 入参），诊断只回被拉槽一行；
    /// anySuccess 只看被拉槽（失败且无上次好数据才为 false）。
    func likedOnlyFeed(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?,
        cloudSongs: [Song],
        onlySlot: String?, carried: [String: [Song]]
    ) async -> (section: RecommendationSection,
                likedDiagnostics: [String], anySuccess: Bool,
                slotStatus: [String: LikedSlotStatus])
    /// v56：四槽收藏指纹（前台快轮询专用）——每槽一次便宜调用，
    /// 指纹串只判等/不等（QQ 网页口第一窗的总数+头部 ID 序 /

    /// 第一页 ID 序+has_more / 酷狗认领喜欢单 id+自报总数）；
    /// 未登录或该槽取指纹失败时不入字典，轮询方跳过该槽。
    /// 槽键固定 "qq" / "ne" / "kg"。
    func favoritesFingerprints(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?
    ) async -> [String: String]
    /// v23（工作流 D）：拉一个推荐歌单的全部歌曲（点开推荐歌单时用）。

    func playlistSongs(
        ref: PlaylistRef, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
        ) async -> [Song]
    /// v35（ITEM I）：收藏 / 取消收藏真写接口——三平台各自调平台
    /// 的收藏写端点并按回执判成败，失败抛错（调用方回滚 + 提示），
    /// 绝不只改本地状态。会话从 SessionStore 取（与 search 同路）。
    func setFavorite(song: Song, collected: Bool) async throws
    /// v35（ITEM J）：网易云盘歌曲列表（/api/v1/cloud/get，会话
    /// EAPI）。不抛错：失败把真实原因放进 failure（云盘页与首页
    /// 诊断共用）。同一份拉取供云盘页与首页合并列表复用。
    func neteaseCloudSongs(
        session: MusicSession
    ) async -> (songs: [Song], failure: String?)
}

extension MusicSourceAPI {
    /// v113：searchAll 默认实现——未逐平台翻页的实现退回
    /// 单页 search（行为与 v112 及之前一致）。
    func searchAll(
        keyword: String, source: MusicSource
    ) async throws -> [Song] {
        try await search(keyword: keyword, source: source)
    }

    /// v57：旧签名兼容壳（无先行回调的全量首页）。
    /// v89：四会话签名（+ 酷狗）。
    func homeFeed(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?
    ) async -> (sections: [RecommendationSection], diagnostic: String,
                slotStatus: [String: LikedSlotStatus]) {
        await homeFeed(
            qqSession: qqSession, neteaseSession: neteaseSession,
            kugouSession: kugouSession,
            onLiked: nil
        )
    }

    /// v57：旧签名兼容壳（四槽全量喜欢 feed）。
    func likedOnlyFeed(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?,
        cloudSongs: [Song]
    ) async -> (section: RecommendationSection,
                likedDiagnostics: [String], anySuccess: Bool,
                slotStatus: [String: LikedSlotStatus]) {
        await likedOnlyFeed(
            qqSession: qqSession, neteaseSession: neteaseSession,
            kugouSession: kugouSession,
            cloudSongs: cloudSongs,
            onlySlot: nil, carried: [:]
        )
    }
}

/// 默认实现：URLSession 直连上游。
/// 请求头与安卓侧下载 fetch 保持一致：只带 `Accept-Encoding: identity`
///（安卓 MediaDownloadTransfer.fetch 就是只带这一个头的 plain OkHttp GET），
/// 登录态用 session 的 credential 作 Cookie（不写进任何日志）。
final class DefaultMusicSourceAPI: MusicSourceAPI {
    private let session: URLSession
    private let config: SourceConfiguration
    /// v34（ITEM 3）：neteaseEAPIJSON 最近一次失败的人话原因（超时 /
    /// HTTP 状态 / 非 JSON），供搜索分支拼进组内小字——此前失败一律
    /// 吞成 nil + 泛化 invalidResponse，且请求没设超时，连接被挂住
    /// 时网易组永远停在「搜索中…」（真机实证）。仅诊断用，竞态无妨。
    private(set) var lastNeteaseEAPIProblem: String?
    /// v36（ITEM P2）：homeFeed 各槽上次好数据（按账号键隔离，
    /// 账号键一变整份作废）。槽失败时组装阶段回退这里的数据，
    /// 一次网络抖动/任务取消不再把已加载好的计数清零。
    private var homeLastGood = HomeFeedLastGood()

    /// v58（提速）：QQ 补全跨刷新缓存——CgiGetTrackInfo 按 mid
    /// 补全过的 Song 按「请求 mid → Song」存内存（曲目目录数据
    /// 不随收藏变化而变，补过的没必要每发刷新重拉 11 波）。
    /// 失效：账号键（session.accountID）变化整份清；写入将超
    /// 上限时先整份清再写（有界）；进程重启自然没（不落盘）。
    private var qqCompletionCache: [String: Song] = [:]
    private var qqCompletionCacheKey: String?
    private static let qqCompletionCacheLimit = 3000
    /// v58（提速）：DissInfo 我喜欢全量列表 60 秒短缓存——尾补
    /// 差集与对齐/回退消费的是同一份全量列表，此前每次
    /// qqLikedSongs 都重拉 11 页。只缓存非空结果；新鲜度口径
    /// 见 V58-NOTES（尾段收敛 ≤60 秒，头部由网页口实时保证）。
    private var qqDissCache: (
        accountID: String, fetchedAt: Date,
        songs: [Song], diagnostic: String
    )?
    private static let qqDissCacheTTL: TimeInterval = 60
    /// v86（设计变更·统一 QQ 登录）：显示名回填记账——已对
    /// 哪个账号回填过昵称（成功才记；一程内不重复拉）。
    private var qqDisplayNameBackfilledFor: String?

    /// v59：收敛对账状态——三喜欢槽函数各自只写自己槽键（与

    /// 模式），homeFeed / likedOnlyFeed 在本程取数完成后按
    /// at >= 本程起点过滤回带（见 slotStatusSnapshot）。
    private var lastLikedSlotStatus: [String: LikedSlotStatus] = [:]
    /// v59：QQ 网页口最近一次服务端总数（qqLikedSongs 本体在
    /// 拿到 web 结果处写，外壳据此组装对账 authority）。
    private var lastQQAuthority: Int?
    /// v60（任务一）：最近一次 QQ 写重试的结论——进程内静态
    /// 存储：播放页与首页持有的是不同的 DefaultMusicSourceAPI
    /// 实例，实例属性互相看不见（与 lastCollectionProbe 的
    /// 单例客户端不同，这里只能走类型级）。组装层经
    /// qqWriteProbeSuffix 拼进 QQ 喜欢诊断行尾，截图可判读
    /// 「重试后成 / 重试仍败 code=X」。
    private static let qqWriteProbeLock = NSLock()
    private static var qqWriteProbeText: String?
    static func recordQQWriteProbe(_ text: String) {
        qqWriteProbeLock.lock()
        qqWriteProbeText = text
        qqWriteProbeLock.unlock()
    }
    static func qqWriteProbeSuffix() -> String {
        qqWriteProbeLock.lock()
        defer { qqWriteProbeLock.unlock() }
        return qqWriteProbeText.map { " \($0)" } ?? ""
    }
    /// v61（任务二 b）：最近一次 QQ 写的逐试参数账——每次
    /// Add/Del 尝试（含 v60 的那次重试）都追加一条「QQ写参
    /// id=<数字id> type=<songType 或空> 试<1/2> code=<回包
    /// 码>」，与上方的重试结论分开存（结论是覆盖式、参数账
    /// 是追加式），组装层两个后缀都拼进 QQ 诊断行。Del 恒
    /// 2001 到底发的是什么 type，下一张截图按此定论。
    private static var qqWriteParamProbeText: String?
    static func recordQQWriteParamProbe(_ text: String) {
        qqWriteProbeLock.lock()
        if let existing = qqWriteParamProbeText {
            qqWriteParamProbeText = existing + " " + text
        } else {
            qqWriteParamProbeText = text
        }
        // v63（任务二③）：参数账只追加会随本程写操作无限膨
        // 胀、把结论越推越靠后——留尾 800 字封顶，最新的一
        // 试永远在行内。
        if let text = qqWriteParamProbeText, text.count > 800 {
            qqWriteParamProbeText = String(text.suffix(800))
        }
        qqWriteProbeLock.unlock()
    }
    static func qqWriteParamProbeSuffix() -> String {
        qqWriteProbeLock.lock()
        defer { qqWriteProbeLock.unlock() }
        return qqWriteParamProbeText.map { " \($0)" } ?? ""
    }
    /// v63（任务二③）：最近一次 QQ 写的复查结论——覆盖式
    /// 单槽（「写后复查 已变/未变/未知」「换typeN后成」），
    /// 与参数账分开存：v62 设备截图里结论没出现在页脚——
    /// 它落进静态探针的时机比写参晚约 6–15 秒（两次静置 +
    /// 两次 DissInfo 全量现拉），截图前最后一次组装发生在
    /// 写参已记、结论未记的空窗里，其后又只有网易单槽快刷
    /// （不重组 QQ 行），结论始终没被组装带出。本槽只存最
    /// 新一条、短串定长，组装时排在写段最前，下一次全量或
    /// QQ 槽组装必带出且位置固定（详见 V63-NOTES 排查节）。
    private static var qqVerifyProbeText: String?
    static func recordQQVerifyProbe(_ text: String) {
        qqWriteProbeLock.lock()
        qqVerifyProbeText = text
        qqWriteProbeLock.unlock()
    }
    static func qqVerifyProbeSuffix() -> String {
        qqWriteProbeLock.lock()
        defer { qqWriteProbeLock.unlock() }
        return qqVerifyProbeText.map { " \($0)" } ?? ""
    }
    /// v63（任务二③）：复查结论统一落点——参数账留全程历
    /// 史、结论槽只留最新，两边同记，组装时结论槽排前。
    static func recordQQVerifyConclusion(_ text: String) {
        recordQQWriteParamProbe(text)
        recordQQVerifyProbe(text)
    }

    // MARK: - v65（任务一）：QQ 删除待定态 + 同歌写门闩

    /// 同歌一笔在途写的「完成票」——异目标的后到写等它落
    /// 定再重判（见 setFavorite 门闩），同目标直接合并。
    private final class QQWriteTurn {
        private let lock = NSLock()
        private var finished = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if finished {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func finish() {
            lock.lock()
            finished = true
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    /// 待定条目（删除 / 收藏共用形状）：token 防竞态——
    /// 用户反悔摘除条目后，对账循环动手前按 token 复核、
    /// 条目已摘一律跳过，绝不回滚用户的新决定。
    private struct QQPendingEntry {
        let song: Song
        let title: String
        let startedAt: Date
        let token: Int
    }

    private static let qqWriteGateLock = NSLock()
    private static var qqInFlightWrites:
        [String: (target: Bool, turn: QQWriteTurn)] = [:]
    private static var qqPendingDeletes: [String: QQPendingEntry] = [:]
    private static var qqPendingAdds: [String: QQPendingEntry] = [:]
    private static var qqPendingTokenCounter = 0
    private static var qqPendingLoopTask: Task<Void, Never>?

    /// 待定总数（诊断行「待定N」用）。
    static func qqPendingCount() -> Int {
        qqWriteGateLock.lock()
        defer { qqWriteGateLock.unlock() }
        return qqPendingDeletes.count + qqPendingAdds.count
    }

    /// 落库用时文案：快拍用 0.1s 粒度、慢收敛用整秒。
    static func qqElapsedText(_ elapsed: TimeInterval?) -> String {
        guard let elapsed else { return "≈?" }
        if elapsed < 10 {
            return "≈" + String(format: "%.1f", elapsed) + "s"
        }
        return "≈" + String(format: "%.0f", elapsed) + "s"
    }

    /// 门闩与待定注册表共用键：与 FavoritesState 同口径
    /// （source|id）。
    private static func qqWriteKey(_ song: Song) -> String {
        "\(song.source.rawValue)|\(song.id)"
    }

    /// FavoritesState 发布过滤用：该歌是否处于 QQ 待定删
    /// 除（待定期内服务端列表仍有它，发布不得把爱心复活）。
    static func isQQPendingDelete(_ song: Song) -> Bool {
        guard song.source == .qq else { return false }
        qqWriteGateLock.lock()
        defer { qqWriteGateLock.unlock() }
        return qqPendingDeletes[qqWriteKey(song)] != nil
    }

    /// Del 三级皆回包可接受、即时复查却未变时登记待定删
    /// 除并启对账循环（登记点在 setFavoriteBody 的
    /// .unchanged 终局）。v63 设备实证：删除其实会落库、
    /// 只是分钟级延迟，即时窗口内判失败纯属误判——待定
    /// 期内爱心保持取消态、不报错，后台对账收尾。
    /// 对账循环启停（须在 qqWriteGateLock 内调用）：无任
    /// 务才启，循环在注册表全空时自清句柄退出。
    private static func ensureQQPendingLoopLocked() {
        if qqPendingLoopTask == nil {
            qqPendingLoopTask = Task {
                await qqPendingReconcileLoop()
            }
        }
    }

    private static func registerQQPendingDelete(song: Song) {
        let key = qqWriteKey(song)
        qqWriteGateLock.lock()
        qqPendingTokenCounter += 1
        qqPendingDeletes[key] = QQPendingEntry(
            song: song, title: String(song.title.prefix(6)),
            startedAt: Date(), token: qqPendingTokenCounter)
        ensureQQPendingLoopLocked()
        qqWriteGateLock.unlock()
        recordQQWriteParamProbe(
            "删待定 \(String(song.title.prefix(6)))")
    }

    /// v65（任务一追加②）：Add 写被接受即登记待定收藏——
    /// 快拍确认后摘除；三拍未中保持在列（发布漏斗并回、
    /// 见 applyQQPendingFilter），交慢收敛确认或超时收尾。
    private static func registerQQPendingAdd(song: Song) {
        let key = qqWriteKey(song)
        qqWriteGateLock.lock()
        qqPendingTokenCounter += 1
        qqPendingAdds[key] = QQPendingEntry(
            song: song, title: String(song.title.prefix(6)),
            startedAt: Date(), token: qqPendingTokenCounter)
        ensureQQPendingLoopLocked()
        qqWriteGateLock.unlock()
        recordQQWriteParamProbe(
            "待定收藏 \(String(song.title.prefix(6)))")
    }

    private static func unregisterQQPendingAdd(song: Song) {
        qqWriteGateLock.lock()
        qqPendingAdds[qqWriteKey(song)] = nil
        qqWriteGateLock.unlock()
    }

    /// v65（任务一追加①）：发布漏斗的待定过滤——两处喜
    /// 欢组装（assembleLikedSection / likedOnlyFeed）在合
    /// 并后、成区前调用：待定删除的真收藏行滤掉（任何一
    /// 路拉取仍含它也不许刷回来）；待定收藏缺失的并回头
    /// 部保持在列（新收藏在前口径）。
    static func applyQQPendingFilter(to songs: [Song]) -> [Song] {
        qqWriteGateLock.lock()
        let deletes = qqPendingDeletes
        let adds = qqPendingAdds
        qqWriteGateLock.unlock()
        guard !deletes.isEmpty || !adds.isEmpty else { return songs }
        var result = songs.filter { song in
            !(song.sourceLabel == nil
                && deletes[qqWriteKey(song)] != nil)
        }
        if !adds.isEmpty {
            let present = Set(result.map { qqWriteKey($0) })
            let missing = adds.values
                .sorted { $0.startedAt > $1.startedAt }
                .map { $0.song }
                .filter { !present.contains(qqWriteKey($0)) }
            if !missing.isEmpty {
                result = missing + result
            }
        }
        return result
    }

    /// 待定对账循环（删除 / 收藏共用）：约每 15 秒一轮，
    /// 每轮只现拉一次 DissInfo 快照判全部待定条目（复用
    /// 写后复查的绕缓存现拉原语）：
    /// - 待定删除：歌消失 = 落库（摘条目、记「待定落库
    ///   + 落库用时」）；约 2 分钟确定仍在、或 4 分钟始
    ///   终无确定值 = 超时回滚（恢复爱心 + 失败提示）。
    /// - 待定收藏：歌出现 = 落库（摘条目、记「待定收藏
    ///   落库 + 落库用时」）；约 2 分钟确定仍不在、或 4
    ///   分钟无确定值 = 超时收尾（撤下在列保持 + 提示）。
    /// 两表全空时自清任务句柄退出——与登记同锁互斥，无
    /// 孤儿窗口。
    private static func qqPendingReconcileLoop() async {
        let checker = DefaultMusicSourceAPI()
        while true {
            qqWriteGateLock.lock()
            if qqPendingDeletes.isEmpty && qqPendingAdds.isEmpty {
                qqPendingLoopTask = nil
                qqWriteGateLock.unlock()
                return
            }
            let deleteEntries = Array(qqPendingDeletes.values)
            let addEntries = Array(qqPendingAdds.values)
            qqWriteGateLock.unlock()
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let session = SessionStore.shared.session(for: .qq),
                  SessionStore.shared.isLoggedIn(.qq) else { continue }
            let snapshot = await checker.qqFreshDissSongs(
                session: session)
            // v82：收割会话（无 encryptUin）DissInfo 永远拉
            // 不到——快照缺席时每轮改取一次网页资产口快照
            // 判全部待定条目，否则对账永远等不到落库信号、
            // 约 2 分钟后误判失败回滚（设计单 A.4 对策，
            // 与 qqFavoriteMembership 的回退同源）。
            let webSnapshot = (snapshot == nil
                && (session.qqEncryptUin ?? "").isEmpty)
                ? await checker.qqWebAssetSnapshot(session: session)
                : nil
            let membershipOf: (Song) -> Bool? = { candidate in
                if let snapshot {
                    return checker.qqIsMember(candidate, in: snapshot)
                }
                if let webSnapshot {
                    return checker.qqIsMember(
                        candidate, in: webSnapshot)
                }
                return nil
            }
            for entry in deleteEntries {
                let key = qqWriteKey(entry.song)
                let membership = membershipOf(entry.song)
                let elapsed = Date().timeIntervalSince(entry.startedAt)
                if membership == false {
                    qqWriteGateLock.lock()
                    var removed = false
                    if qqPendingDeletes[key]?.token == entry.token {
                        qqPendingDeletes[key] = nil
                        removed = true
                    }
                    qqWriteGateLock.unlock()
                    guard removed else { continue }
                    recordQQWriteParamProbe(
                        "待定落库 \(entry.title)"
                        + " 落库用时\(qqElapsedText(elapsed))")
                } else if (membership == true && elapsed > 120)
                    || elapsed > 240 {
                    qqWriteGateLock.lock()
                    var removed = false
                    if qqPendingDeletes[key]?.token == entry.token {
                        qqPendingDeletes[key] = nil
                        removed = true
                    }
                    qqWriteGateLock.unlock()
                    guard removed else { continue }
                    recordQQWriteParamProbe(
                        "待定超时回滚 \(entry.title)")
                    FavoritesState.shared.set(
                        entry.song, collected: true)
                    FavoritesState.shared.noteFailureNotice(
                        "QQ音乐取消收藏未成功：《\(entry.song.title)》"
                        + "服务端长时间未确认删除，已恢复为收藏")
                }
            }
            for entry in addEntries {
                let key = qqWriteKey(entry.song)
                let membership = membershipOf(entry.song)
                let elapsed = Date().timeIntervalSince(entry.startedAt)
                if membership == true {
                    qqWriteGateLock.lock()
                    var removed = false
                    if qqPendingAdds[key]?.token == entry.token {
                        qqPendingAdds[key] = nil
                        removed = true
                    }
                    qqWriteGateLock.unlock()
                    guard removed else { continue }
                    recordQQWriteParamProbe(
                        "待定收藏落库 \(entry.title)"
                        + " 落库用时\(qqElapsedText(elapsed))")
                } else if (membership == false && elapsed > 120)
                    || elapsed > 240 {
                    qqWriteGateLock.lock()
                    var removed = false
                    if qqPendingAdds[key]?.token == entry.token {
                        qqPendingAdds[key] = nil
                        removed = true
                    }
                    qqWriteGateLock.unlock()
                    guard removed else { continue }
                    recordQQWriteParamProbe(
                        "待定收藏超时 \(entry.title)")
                    FavoritesState.shared.set(
                        entry.song, collected: false)
                    FavoritesState.shared.noteFailureNotice(
                        "QQ音乐收藏未成功：《\(entry.song.title)》"
                        + "服务端长时间未确认收藏，已取消收藏显示")
                }
            }
        }
    }
    /// v59：网易喜欢歌单最近一次 trackCount（neteaseLibrary
    /// 本体在拿到歌单列表处写，likelist 胜出时同样有效）。
    private var lastNEAuthority: Int?
    /// v59：DissInfo 最近一次现拉的 ID 全集快照（交集裁剪用，
    /// qqLikedSongsViaDissFresh 收尾写）：complete = 实拉条数
    /// == 服务端自报 total（拉齐才有资格当裁剪基准）；total
    /// 一并留存供诊断判读。缓存外壳回缓存份时不写本快照——
    /// 快照的 fetchedAt 始终是真实现拉时刻，裁剪新鲜度按它算。
    private var lastDissSet: (
        ids: Set<String>, total: Int?, complete: Bool, fetchedAt: Date
    )?
    /// v59（任务五）：DissInfo 最近一次现拉的第一条条目顶层
    /// 键名（只键名）——QQ 两口键名全表与网页口首键对照，
    /// 定论 Diss 条目有没有收藏时间字段。
    private var lastDissFirstKeys: String = ""
    /// v61（任务一）：序检探针素材——qqLikedSongsImpl 各发布
    /// 路在返回前记下「网页口序」（发布基底前 5 首标题、各截
    /// 6 字、逗号连接），外壳 qqLikedSongs 重排后拼「序检
    /// 网[…]·D[…]·发[…]」，一屏判读网页序 / DissInfo 序 /
    /// 发布序三者是否一致。
    private var lastQQBaseOrderText: String = ""

    /// 续两次相同」判据用；排序后拼接再走 FNV 短哈希，条数
    /// 一并入串防空集与单集撞哈希。
    static func idSetHash(_ songs: [Song]) -> String {
        let joined = songs.map { $0.id }.sorted()
            .joined(separator: ",")
        return String(CryptoKit.SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)) + "·\(songs.count)"
    }

    /// v59：按取数起点过滤收敛状态——只回带本程（since 之后）
    /// 真正写下的槽，防 onlySlot 单槽刷新把上程他槽的旧状态
    /// 误报成本程对账。
    private func slotStatusSnapshot(
        since start: Date, slots: [String]
    ) -> [String: LikedSlotStatus] {
        var out: [String: LikedSlotStatus] = [:]
        for slot in slots {
            if let status = lastLikedSlotStatus[slot],
               status.at >= start {
                out[slot] = status
            }
        }
        return out
    }

    /// v36（ITEM P2/P3）：API 专用会话——此前用 URLSession.shared，
    /// 其 timeoutIntervalForResource 是默认 7 天，单个请求只有
    /// URLRequest.timeoutInterval（请求间空闲超时）一道闸，对端
    /// 涓流/半开连接能把一发请求拖到远超 20 秒（首页串行链与搜索
    /// 赛跑都被它拖死过）。专用配置给每发请求再加 30 秒**总时长**
    /// 硬顶（resource），与 20 秒请求超时叠加，任何一发请求都必
    /// 在有限时间内落地。播放流走 AVPlayer、下载走 DownloadService
    /// 自己的会话，都不经这里。
    static let apiSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// v46：三喜欢槽取数「绕缓存」开关（TaskLocal）——likedOnlyFeed
    /// 在三槽取数闭包内绑为 true，执行层（perform / neteaseEAPIJSON

    /// .reloadIgnoringLocalAndRemoteCacheData。缘起：v45 实测 QQ、


    /// 同时超 15 秒不更新不像单平台传播延迟，更像重复请求被
    /// URLCache 端回旧响应。原策略：apiSession 为 ephemeral 配置
    /// （无盘缓存，但仍有内存 URLCache），请求从未显式设
    /// cachePolicy、走默认 .useProtocolCachePolicy，服务端/中
    /// 间层给的缓存头能让旧响应被直接端回。绑定只覆盖
    /// likedOnlyFeed 的三槽（含 homeAttempt 重试），homeFeed
    /// 全量加载不绑、不受影响。
    @TaskLocal static var bypassResponseCache = false

    /// v47：三喜欢槽取数「随机参数破服务端边缘缓存」开关
    /// （TaskLocal）——绑定期内每发喜欢列表请求都附加一个逐发
    /// 不同的无害参数 `_juhe_ts`（毫秒时间戳）：QQ 加在 JSON
    /// body 顶层、网易加在 EAPI payload 内（随明文一起加密）、

    /// 逐平台不破签的考据见 V47-NOTES。缘起：v46 设备实测自动
    /// 同步在跑、我方缓存已绕、连验追到 +60 秒，QQ 服务端对同
    /// 一条查询仍回总数 1124（实际 1123）——最像平台边缘按
    /// URL/请求体把这条查询缓存了，换个参数即换一条缓存键。
    /// 绑定点：likedOnlyFeed 三槽（与 bypassResponseCache 并
    /// 绑）+ homeFeed 三喜欢槽（仅绑本开关，全量加载的喜欢取
    /// 数同样要破缓存；bypass 的绑定范围维持 v46 不动）。
    @TaskLocal static var bustServerCache = false

    /// v59：手动强制刷新绑定期 DissInfo 禁用 60 秒短缓存的
    /// 开关（TaskLocal）——RecommendationsService.load 在
    /// syncSource == "手动" 时把 homeFeed 调用包在本绑定里：
    /// 交集裁剪（任务四）的基准集必须是本程现拉的，手动路
    /// 绝不许拿一分钟前的 Diss 快照裁人。自动路不绑、缓存
    /// 照旧（裁剪另有 <15 秒新鲜度闸兜底）。
    @TaskLocal static var forceFreshDiss = false

    /// v47：破缓存参数值——每发请求构造时现算，逐发不同。
    static var juheBustTimestamp: String {
        "\(Int(Date().timeIntervalSince1970 * 1000))"
    }

    init(session: URLSession = DefaultMusicSourceAPI.apiSession, config: SourceConfiguration = .default) {
        self.session = session
        self.config = config
    }

    // MARK: - 搜索

    func search(keyword: String, source: MusicSource) async throws -> [Song] {
        // v83：酷狗搜索走 KugouClient（song_search_v2 无签名口，
        // 游客可搜；有会话时带 userid/token/mid）。
        if source == .kugou {
            let session = SessionStore.shared.session(for: .kugou)
            return try await KugouClient.shared.search(
                keyword: keyword, session: session)
        }
        // v140：汽水搜索走 SodaClient（PC Web 免签路，
        // 有会话带 cookie）。
        if source == .qishui {
            let session = SessionStore.shared.session(for: .qishui)
            return try await SodaClient.shared.search(
                keyword: keyword, session: session)
        }
        // v147：酷狗概念版/咪咕搜索走各自 client。
        if source == .kugouLite {
            return try await KugouLiteClient.shared.search(
                keyword: keyword)
        }
        if source == .migu {
            return try await MiguClient.shared.search(
                keyword: keyword)
        }

        // 游标翻页在 client 内）——v87 起的原生面收藏/搜索
        // 已被设备判死（1000016/106），用户拍板退回
        // 2026-11-30 实证的老路（见 V113-NOTES 审计）。

        // 抛错，不回落原生。

        // v25（审计 C）：网易搜索改直连官方 EAPI /api/cloudsearch/pc
        // （安卓网关同款端点，游客可读），不再经中继 ncm/cloudsearch
        // ——中继数据库故障、全部 ncm/* 一律 HTTP 500，真机文案
        // 「下载服务器返回 500」即此。响应 {result:{songs:[...]}}
        // 与既有解码器兼容（转回 Data 复用同一解析路）。
        // v35（ITEM D 定因）：此前写死 session: nil 走纯游客路——
        // 2026-11-29 VM 探针以代码同形状实打：端点/加密/参数全对
        // （复打可回 code=200、273 首），但冷指纹匿名请求会被风控
        // 抽中 code=-462「请完成验证操作」直接拒；每日推荐/推荐
        // 歌单等好路都透传登录会话（MUSIC_U/__csrf 进 header 与
        // Cookie 头），唯独搜索把会话丢了。改与好路同款：有会话

        if source == .netease {
            guard let json = await neteaseEAPIJSON(
                apiPath: "/api/cloudsearch/pc",
                payload: [
                    "s": keyword, "type": 1, "limit": 20, "offset": 0,
                    "total": true,
                ],
                session: SessionStore.shared.session(for: .netease)
            ) else {
                // v34（ITEM 3）：把真实原因（超时/HTTP 状态）带出去，
                // 不再塌缩成一句泛化的「无法解析」。
                throw SourceError.network(NSError(
                    domain: "JuheMusic.neteaseSearch", code: -1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "网易搜索失败：\(lastNeteaseEAPIProblem ?? "无响应")"]
                ))
            }
            guard (json["code"] as? Int) == 200 else {
                let code = (json["code"] as? Int) ?? -1
                let message = (json["message"] as? String)
                    ?? (json["msg"] as? String) ?? ""
                throw SourceError.network(NSError(
                    domain: "JuheMusic.neteaseSearch", code: code,
                    userInfo: [NSLocalizedDescriptionKey:
                        "网易搜索被拒（code \(code)\(message.isEmpty ? "" : "：\(message)")）"]
                ))
            }
            guard let data = try? JSONSerialization.data(withJSONObject: json) else {
                throw SourceError.invalidResponse
            }
            return try SearchResponseDecoder.songs(from: data, source: source)
        }
        let request = try SourceEndpoints.searchRequest(
            keyword: keyword, source: source, config: config
        )
        let data = try await perform(request)
        return try SearchResponseDecoder.songs(from: data, source: source)
    }

    /// v113（V99-SPEC 1）：搜索全量——搜索格展开时调用，
    /// 按各平台翻页机制拉到尽头：QQ client_search_cp 的
    /// p 页码、网易 cloudsearch 的 offset、酷狗 page、

    /// 按 id 去重保序；页上限 50 防失控；首面失败按各面
    /// 既有口径抛错，后续页失败/空页即收口回已拉部分。
    func searchAll(
        keyword: String, source: MusicSource
    ) async throws -> [Song] {
        switch source {
        case .kugou:
            let session = SessionStore.shared.session(for: .kugou)
            return try await KugouClient.shared.searchAll(
                keyword: keyword, session: session)
        case .netease:
            return try await neteaseSearchAll(keyword: keyword)
        case .qq:
            return try await qqSearchAll(keyword: keyword)
        case .qishui:
            let session = SessionStore.shared.session(for: .qishui)
            return try await SodaClient.shared.searchAll(
                keyword: keyword, session: session)
        case .kugouLite:
            return try await KugouLiteClient.shared.searchAll(
                keyword: keyword)
        case .migu:
            return try await MiguClient.shared.searchAll(
                keyword: keyword)
        }
    }

    /// v113：网易搜索全量——cloudsearch/pc 以 limit 20、
    /// offset 步进翻页，直到累计达 result.songCount 或
    /// 短页。首面失败与 search() 同口径抛错（带真实原因）。
    private func neteaseSearchAll(keyword: String) async throws -> [Song] {
        let pageSize = 20
        var collected: [Song] = []
        var seen = Set<String>()
        var rawCount = 0
        var offset = 0
        for _ in 0..<50 {
            guard let json = await neteaseEAPIJSON(
                apiPath: "/api/cloudsearch/pc",
                payload: [
                    "s": keyword, "type": 1,
                    "limit": pageSize, "offset": offset,
                    "total": true,
                ],
                session: SessionStore.shared.session(for: .netease)
            ) else {
                if collected.isEmpty {
                    throw SourceError.network(NSError(
                        domain: "JuheMusic.neteaseSearch", code: -1,
                        userInfo: [NSLocalizedDescriptionKey:
                            "网易搜索失败：\(lastNeteaseEAPIProblem ?? "无响应")"]
                    ))
                }
                break
            }
            guard (json["code"] as? Int) == 200 else {
                if collected.isEmpty {
                    let code = (json["code"] as? Int) ?? -1
                    let message = (json["message"] as? String)
                        ?? (json["msg"] as? String) ?? ""
                    throw SourceError.network(NSError(
                        domain: "JuheMusic.neteaseSearch", code: code,
                        userInfo: [NSLocalizedDescriptionKey:
                            "网易搜索被拒（code \(code)\(message.isEmpty ? "" : "：\(message)")）"]
                    ))
                }
                break
            }
            guard let data = try? JSONSerialization.data(
                withJSONObject: json) else { break }
            let page = (try? SearchResponseDecoder.songs(
                from: data, source: .netease)) ?? []
            rawCount += page.count
            for song in page where seen.insert(song.id).inserted {
                collected.append(song)
            }
            let resultDict = json["result"] as? [String: Any]
            let total = (resultDict?["songCount"] as? Int)
                ?? rawCount
            if page.count < pageSize || rawCount >= total { break }
            offset += pageSize
        }
        return collected
    }

    /// v113：QQ 搜索全量——client_search_cp 以 n=20、
    /// p 页码翻页，直到累计达 data.song.totalnum 或短页。
    /// 首面失败照 search() 抛错，后续页失败即收口。
    private func qqSearchAll(keyword: String) async throws -> [Song] {
        var collected: [Song] = []
        var seen = Set<String>()
        var rawCount = 0
        var page = 1
        for _ in 0..<50 {
            let data: Data
            do {
                let request = try SourceEndpoints.qqSearchRequest(
                    keyword: keyword, page: page, config: config)
                data = try await perform(request)
            } catch {
                if collected.isEmpty { throw error }
                break
            }
            let songs: [Song]
            do {
                songs = try SearchResponseDecoder.songs(
                    from: data, source: .qq)
            } catch {
                if collected.isEmpty { throw error }
                break
            }
            rawCount += songs.count
            for song in songs where seen.insert(song.id).inserted {
                collected.append(song)
            }
            var total: Int?
            if let json = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any],
               let dataDict = json["data"] as? [String: Any],
               let songDict = dataDict["song"] as? [String: Any] {
                total = songDict["totalnum"] as? Int
            }
            if songs.count < 20 { break }
            if let total, rawCount >= total { break }
            page += 1
        }
        return collected
    }

    // MARK: - 取播放地址（核心：按安卓侧构造方式复现）

    func resolveURL(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?
    ) async throws -> AudioSource {
        // QQ：v22 走 musicu.fcg UrlGetVkey 安卓同款（见 qqResolveRequest）。
        // 网易：中继 ncm/song/url，level=auto。
        // allowDolby 对应安卓侧的 supportsDolby：AUTO/DOLBY 时播放侧为 true，
        // 下载侧此前恒 false 是 v2 之前下载失败的原因之一；iOS 侧与播放侧一致。
        // v22：全程写播放诊断（音源 / 服务端 code / 是否取到地址 / host / 失败
        // 原因）到 PlaybackDiagnosticCenter，播放页小字展示——v21 之前取址失败
        // 被 PlaybackService 静默吞掉，用户只能报「没反应」。
        // v23（工作流 A）：QQ 改走候选循环取址（安卓 songUrl 原样：按档位
        // 候选列表逐个 filename 请求，逐个看 midurlinfo 的 result 与 purl，
        // sip 过滤 + Range 探测），不再只发一个候选。
        if song.source == .qq {
            return try await qqResolve(
                song: song, quality: quality, allowDolby: allowDolby, session: session
            )
        }
        // v23（工作流 B）：网易无会话时改走官方 EAPI 直连匿名取址
        // （/api/song/enhance/player/url/v1，安卓 gateway 同款），不再走
        // 中继——中继对未登录的 ncm/song/url 返回 401，v22 真机误报
        // 「登录已过期」。
        // v25（审计 F.2）：有会话也走同一 EAPI 直连，会话 Cookie 并入
        // header（与安卓网关同构）——中继数据库故障后 ncm/song/url
        // 同样不可用；中继自此只剩登录的 ncmbind 通道（LoginService）。
        if song.source == .netease {
            return try await neteaseAnonymousResolve(
                song: song, quality: quality, allowDolby: allowDolby,
                session: session
            )
        }


        // record 由 client 内部门控（不可用即抛「需要登录

        // quality 固定 standard；成败写播放诊断。

        // v83：酷狗取址走 KugouClient（三路串行回退：H5 网关
        // 签名路 → 移动老口 → Web 口）。成败写播放诊断（同

        // （standard → .standard，其余 → .exhigh）。
        if song.source == .kugou {
            do {
                let resolved = try await KugouClient.shared.resolvePlayURL(
                    song: song, quality: quality, session: session
                )
                guard let url = URL(string: resolved.url) else {
                    throw SourceError.noURLReturned
                }
                PlaybackDiagnosticCenter.shared.record(
                    "酷狗音乐 取址成功（\(url.host ?? "")）"
                )
                return AudioSource(
                    url: url, md5: nil, format: nil,
                    quality: resolved.level == "standard"
                        ? .standard : .exhigh,
                    isDolby: false, isFromCache: false, cacheKey: nil
                )
            } catch {
                PlaybackDiagnosticCenter.shared.record(
                    "酷狗音乐 取址失败：\(error.localizedDescription)"
                )
                throw error
            }
        }
        // v140：汽水取址走 SodaClient（明文回远程 URL；
        // 加密整文件下载解密进缓存回本地 file，
        // isFromCache=true，播放/下载两侧均认本地源）。
        if song.source == .qishui {
            do {
                let audio = try await SodaClient.shared
                    .resolvePlayURL(song: song, session: session)
                PlaybackDiagnosticCenter.shared.record(
                    "汽水音乐 取址成功（\(audio.url.host ?? "本地解密文件")）"
                )
                return audio
            } catch {
                PlaybackDiagnosticCenter.shared.record(
                    "汽水音乐 取址失败：\(error.localizedDescription)"
                )
                throw error
            }
        }
        // v147：概念版/咪咕取址走各自 client（试听照播，
        // 会员专属抛错不绕付费墙）。
        if song.source == .kugouLite || song.source == .migu {
            do {
                let audio: AudioSource
                if song.source == .kugouLite {
                    audio = try await KugouLiteClient.shared
                        .resolvePlayURL(
                            song: song, session: session,
                            quality: quality)
                } else {
                    audio = try await MiguClient.shared
                        .resolvePlayURL(
                            song: song, session: session,
                            quality: quality)
                }
                PlaybackDiagnosticCenter.shared.record(
                    "\(song.source.displayName) 取址成功（\(audio.url.host ?? "本地文件")）"
                )
                return audio
            } catch {
                PlaybackDiagnosticCenter.shared.record(
                    "\(song.source.displayName) 取址失败：\(error.localizedDescription)"
                )
                throw error
            }
        }
        let request: URLRequest
        do {
            request = try SourceEndpoints.resolveRequest(
                song: song, quality: quality, allowDolby: allowDolby,
                session: session, config: config
            )
        } catch {
            PlaybackDiagnosticCenter.shared.record(
                "\(song.source.displayName) 取址失败：请求构造失败（\(error.localizedDescription)）"
            )
            throw error
        }
        let data: Data
        do {
            data = try await perform(request)
        } catch {
            PlaybackDiagnosticCenter.shared.record(
                "\(song.source.displayName) 取址失败：\(error.localizedDescription)"
            )
            throw error
        }
        let audio = try SourceResponseDecoder.audioSource(
            from: data, song: song, quality: quality, allowDolby: allowDolby
        )
        PlaybackDiagnosticCenter.shared.record(
            Self.resolveDiagnostic(song: song, data: data, audio: audio)
        )
        guard let audio else {
            // 响应里没有可用地址：对标安卓 url 为空抛出的无 message 异常。
            throw SourceError.noURLReturned
        }
        return audio
    }

    /// v22：一次取址尝试的诊断行：音源 + 服务端 code + 是否取到地址（+host）。
    private static func resolveDiagnostic(
        song: Song, data: Data, audio: AudioSource?
    ) -> String {
        let sourceName = song.source.displayName
        guard let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return "\(sourceName) 取址：响应不是 JSON"
        }
        var codeText = "code=?"
        switch song.source {
        case .qq:
            let req = (json["music.vkey.GetVkey.UrlGetVkey"] as? [String: Any])
                ?? (json["req_0"] as? [String: Any])
            if let code = (req?["code"] as? Int) ?? (json["code"] as? Int) {
                codeText = "code=\(code)"
            }
        case .netease:
            if let code = json["code"] as? Int {
                codeText = "code=\(code)"
            }
        case .kugou:
            // 酷狗不经本路（resolveURL 已在 KugouClient 分支处理），
            // 仅为穷举完整保留。
            break
        case .qishui:
            // 汽水不经本路（resolveURL 已在 SodaClient 分支处理）。
            break
        case .kugouLite, .migu:
            break
        }
        if let audio {
            let host = audio.url.host ?? "本地文件"
            return "\(sourceName) 取址 \(codeText)，已取到地址（\(host)）"
        }
        return "\(sourceName) 取址 \(codeText)，未取到地址"
    }

    // MARK: - QQ 候选循环取址（v23 工作流 A，安卓 songUrl 原样）

    /// 安卓 QqMusicStreamQuality.candidates(level) + candidates("standard")
    /// 的 iOS 可播子集：ogg 候选（O800/O601/O801）AVPlayer 播不了，剔除，
    /// 其余保持安卓顺序；末尾统一并上 standard 候选并去重（安卓原样）。
    private static func qqCandidates(
        quality: AudioQuality, allowDolby: Bool
    ) -> [(prefix: String, ext: String)] {
        let level: [(String, String)]
        switch quality {
        case .standard:
            level = [("M500", "mp3"), ("C400", "m4a")]
        case .exhigh:
            // 安卓 exhigh 原序：O800(ogg) / M800 / O601(ogg) / C600。
            level = [("M800", "mp3"), ("C600", "m4a")]
        case .dolby:
            // 安卓 dolby 仅在 supportsDolby 时给 D008/D004，否则回本档列表。
            level = allowDolby
                ? [("D008", "mp4"), ("D004", "mp4")]
                : [("M500", "mp3"), ("C400", "m4a"), ("M800", "mp3"),
                   ("F000", "flac"), ("RS01", "flac"), ("Q000", "flac"),
                   ("AI00", "flac")]
        case .auto:
            // 安卓 auto 原序：M500 / C400 / M800 / O800(ogg) / F000 / RS01 /
            // Q000 / AI00。
            level = [("M500", "mp3"), ("C400", "m4a"), ("M800", "mp3"),
                     ("F000", "flac"), ("RS01", "flac"), ("Q000", "flac"),
                     ("AI00", "flac")]
        }
        var seen = Set<String>()
        return (level + [("M500", "mp3"), ("C400", "m4a")]).filter {
            seen.insert("\($0.0).\($0.1)").inserted
        }.map { (prefix: $0.0, ext: $0.1) }
    }

    /// 安卓 songUrl 主循环：逐候选发 UrlGetVkey → 看 midurlinfo[0] 的
    /// result 与 purl/wifiurl/flowurl → sip 过滤拼接 → Range 探测首个
    /// 非 404。每一步都写进诊断行（文件名 / mid 来源 / result / purl 长），
    /// 下次截图即可定版，不再只有一句「code=0，未取到地址」。
    private func qqResolve(
        song: Song, quality: AudioQuality, allowDolby: Bool, session: MusicSession?
    ) async throws -> AudioSource {
        // 安卓：mediaMid 不合 [A-Za-z0-9]{1,64} 时回退用 songmid 本身。
        let midPattern = "^[A-Za-z0-9]{1,64}$"
        let midIsValid = song.mediaMid.map {
            $0.range(of: midPattern, options: .regularExpression) != nil
        } ?? false
        let fileMid = midIsValid ? (song.mediaMid ?? song.id) : song.id
        let midLabel = song.mediaMid == nil
            ? "无mediaMid,用songmid"
            : (midIsValid ? "mediaMid" : "mediaMid非法,用songmid")
        // v24（V24-AUDIT A.5）：身份与 mid 拆开打印——authst 只报有/无
        // 与长度（值不进诊断），直存字段为空时明示「authst缺失」；
        // songmid、mediaMid 及其来源分开列，下次截图即可在审计
        // A.4-1（authst 缺失）与 A.4-2（mid 对错位）之间一锤定音。
        let authstLabel: String
        if let storedKey = session?.qqMusicKey, !storedKey.isEmpty {
            authstLabel = "authst=有（长\(storedKey.count)）"
        } else {
            authstLabel = "authst缺失"
        }
        let midDetail = "songmid=\(song.id) mediaMid=\(song.mediaMid ?? "无")"
            + "（\(midLabel)） \(authstLabel)"
        var attempts: [String] = []
        var lastTopCode: Int?
        for candidate in Self.qqCandidates(quality: quality, allowDolby: allowDolby) {
            if Task.isCancelled { throw CancellationError() }
            let filename = "\(candidate.prefix)\(song.id)\(fileMid).\(candidate.ext)"
            let request: URLRequest
            do {
                request = try SourceEndpoints.qqResolveRequest(
                    song: song, filename: filename, session: session
                )
            } catch {
                attempts.append("\(filename):请求构造失败")
                continue
            }
            let data: Data
            do {
                data = try await perform(request)
            } catch let error as SourceError {
                attempts.append("\(filename):\(error.errorDescription ?? "请求失败")")
                continue
            } catch {
                attempts.append("\(filename):\(error.localizedDescription)")
                continue
            }
            guard let json = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any] else {
                attempts.append("\(filename):响应非JSON")
                continue
            }
            let req = (json["music.vkey.GetVkey.UrlGetVkey"] as? [String: Any])
                ?? (json["req_0"] as? [String: Any])
            if let code = (req?["code"] as? Int) ?? (json["code"] as? Int) {
                lastTopCode = code
            }
            guard let reqData = req?["data"] as? [String: Any],
                  let infos = reqData["midurlinfo"] as? [[String: Any]],
                  let info = infos.first else {
                attempts.append("\(filename):无midurlinfo")
                continue
            }
            let result = (info["result"] as? Int) ?? -1
            var part = ""
            for key in ["purl", "wifiurl", "flowurl"] {
                if let value = info[key] as? String, !value.isEmpty {
                    part = value
                    break
                }
            }
            if part.isEmpty {
                attempts.append("\(filename):result=\(result) purl长=0")
                continue
            }
            // purl 本身是完整 http 地址时直接用（安卓原样）。
            var candidateURLs: [String] = []
            if part.hasPrefix("http") {
                candidateURLs = [part]
            } else {
                var sips: [String] = []
                for raw in (reqData["sip"] as? [String]) ?? [] {
                    guard var components = URLComponents(string: raw),
                          let host = components.host?.lowercased(),
                          host == "qq.com" || host.hasSuffix(".qq.com")
                            || host == "gtimg.cn" || host.hasSuffix(".gtimg.cn"),
                          components.user == nil, components.password == nil
                    else { continue }
                    components.scheme = "https"
                    guard var sip = components.string else { continue }
                    if !sip.hasSuffix("/") { sip += "/" }
                    if !sips.contains(sip) { sips.append(sip) }
                }
                sips = Array(sips.prefix(2))
                sips.append("https://isure.stream.qqmusic.qq.com/")
                candidateURLs = sips.map { $0 + part }
            }
            if let urlString = await firstPlayableQQURL(from: candidateURLs),
               let url = URL(string: urlString) {
                PlaybackDiagnosticCenter.shared.record(
                    "QQ音乐 取址 code=\(lastTopCode ?? 0) 成功：\(filename)"
                    + "（\(midDetail)）result=\(result) purl长=\(part.count)"
                    + " host=\(url.host ?? "?")"
                )
                return AudioSource(
                    url: url, md5: nil, format: candidate.ext,
                    quality: quality, isDolby: allowDolby && quality == .dolby,
                    isFromCache: false, cacheKey: nil
                )
            }
            attempts.append("\(filename):result=\(result) purl长=\(part.count) 探测全404")
        }
        PlaybackDiagnosticCenter.shared.record(
            "QQ音乐 取址 code=\(lastTopCode ?? -1) 未取到地址（\(midDetail)）："
            + attempts.joined(separator: "；")
        )
        throw SourceError.noURLReturned
    }

    /// 安卓 firstNonMissingQqUrl：逐个 Range 探测（bytes=0-0），
    /// qq/gtimg 域名才真探测（网络异常视为可用、非 404 即命中），
    /// 其它域名直接接受；最多探测 6 个。
    private func firstPlayableQQURL(from urls: [String]) async -> String? {
        var probes = 0
        for urlString in urls {
            guard let url = URL(string: urlString) else { continue }
            let host = url.host?.lowercased() ?? ""
            let isQQHost = host == "qq.com" || host.hasSuffix(".qq.com")
                || host == "gtimg.cn" || host.hasSuffix(".gtimg.cn")
            if !isQQHost { return urlString }
            if probes >= 6 { break }
            probes += 1
            var request = URLRequest(url: url)
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            do {
                let (_, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                    continue
                }
                return urlString
            } catch {
                // 安卓：IOException → 接受该地址（探测失败不等于资源不存在）。
                return urlString
            }
        }
        return nil
    }

    // MARK: - 网易无会话匿名取址（v23 工作流 B，安卓 gateway 同款 EAPI 直连）

    /// 安卓 MusicRepository.source → NeteaseGateway.request("ncm/song/url")
    /// 的直连形状：EAPI POST /api/song/enhance/player/url/v1，
    /// payload {ids: "[<id>]", level, encodeType: "flac"}（level=sky 时加
    /// immerseType: "c51"），header 为桌面指纹 + 本机 deviceId。
    /// 官方接口对免费歌曲匿名即返回地址；VIP/无版权歌曲返回 data[0].url
    /// 为空——诊断行把这两种情况与网络/服务端错误分开写明，不再误报
    /// 「登录已过期」。
    /// v25（审计 F.2）：带会话时同一路直连，会话 Cookie 并入 header
    /// （函数名保留历史叫法，实际已是网易取址的唯一路径）。
    private func neteaseAnonymousResolve(
        song: Song, quality: AudioQuality, allowDolby: Bool,
        session: MusicSession?
    ) async throws -> AudioSource {
        let level: String
        switch quality {
        case .standard: level = "standard"
        case .exhigh, .auto: level = "exhigh"
        case .dolby: level = "sky"
        }
        var payload: [String: Any] = [
            "ids": "[\(song.id)]",
            "level": level,
            "encodeType": "flac",
        ]
        if level == "sky" { payload["immerseType"] = "c51" }
        let apiPath = "/api/song/enhance/player/url/v1"
        let hasSession = !(session?.credential ?? "").isEmpty
        guard let params = NeteaseEAPI.params(
            path: apiPath, payload: payload, headerBusiness: [:],
            deviceId: NeteaseDeviceID.current(),
            requestId: "\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))",
            cookies: Self.neteaseJarCookies(session: session)
        ) else {
            PlaybackDiagnosticCenter.shared.record("网易云音乐 取址失败：请求构造失败")
            throw SourceError.invalidResponse
        }
        var request = URLRequest(
            url: URL(string: "https://interfacepc.music.163.com/eapi/song/enhance/player/url/v1")!
        )
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue(NeteaseEAPI.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        // v29（审计 §3.1）：Cookie 头改带罐+会话的合并值，游客
        // （无会话）也带罐——此前游客取址一枚 cookie 都不带。
        let cookieHeader = LoginService.cookieHeader(
            from: Self.neteaseJarCookies(session: session)
        )
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = "params=\(params)".data(using: .utf8)
        let data: Data
        let http: HTTPURLResponse
        do {
            let (rawData, response) = try await self.session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                PlaybackDiagnosticCenter.shared.record("网易云音乐 取址失败：无 HTTP 响应")
                throw SourceError.invalidResponse
            }
            data = rawData
            http = httpResponse
            // v29（审计 §3.1）：取址响应同样养罐（每发响应都并入）。
            NeteaseCookieJar.capture(from: httpResponse)
        } catch let error as SourceError {
            throw error
        } catch {
            PlaybackDiagnosticCenter.shared.record(
                "网易云音乐 取址失败：网络异常（\(error.localizedDescription)）"
            )
            throw SourceError.network(error)
        }
        guard (200..<300).contains(http.statusCode) else {
            PlaybackDiagnosticCenter.shared.record(
                "网易云音乐 取址失败：服务端 HTTP \(http.statusCode)"
            )
            throw SourceError.httpStatus(http.statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            PlaybackDiagnosticCenter.shared.record("网易云音乐 取址失败：响应不是 JSON")
            throw SourceError.invalidResponse
        }
        let code = (json["code"] as? Int) ?? -1
        let items = (json["data"] as? [[String: Any]]) ?? []
        let first = items.first
        if let rawURL = first?["url"] as? String, !rawURL.isEmpty {
            var urlString = rawURL
            if urlString.hasPrefix("http://") {
                urlString = "https://" + String(urlString.dropFirst("http://".count))
            }
            if let url = URL(string: urlString) {
                PlaybackDiagnosticCenter.shared.record(
                    "网易云音乐 取址 code=\(code)，已取到地址（\(url.host ?? "?")，"
                    + (hasSession ? "EAPI 直连·带会话）" : "匿名直连）")
                )
                return AudioSource(
                    url: url,
                    md5: first?["md5"] as? String,
                    format: first?["type"] as? String,
                    quality: quality, isDolby: allowDolby && quality == .dolby,
                    isFromCache: false, cacheKey: nil
                )
            }
        }
        // 服务端应答了但没给地址：多为 VIP/无版权/需登录——与传输错误分开。
        let itemCode = (first?["code"] as? Int) ?? code
        PlaybackDiagnosticCenter.shared.record(
            hasSession
                ? "网易云音乐 取址 code=\(code)：已登录仍取不到地址（条目 code=\(itemCode)，"
                    + "多为无版权歌曲）"
                : "网易云音乐 取址 code=\(code)：此歌未登录取不到地址（条目 code=\(itemCode)，"
                    + "多为 VIP 或无版权歌曲，登录网易云后可播）"
        )
        throw SourceError.noURLReturned
    }

    // MARK: - 网易 EAPI 直连通用口（v25，审计 C/E/F.2）

    /// 安卓 NeteaseGateway 同构的 EAPI 直连：POST interfacepc +
    /// "eapi" + apiPath 去掉 "/api" 前缀，body 只发 params=<EAPI
    /// 密文>，桌面指纹头与匿名取址同款。session 有凭证时把会话
    /// Cookie 并入 EAPI header（v23-F 已对齐的构造）并同时带
    /// Cookie 头；游客读路传 nil。失败 / 非 2xx / 非 JSON 一律
    /// 返回 nil，调用方写诊断，不抛错。
    /// v25 起网易全部读路走这里，不再经中继——中继数据库故障，
    /// 全部 ncm/* 路由一律 HTTP 500（审计 C/F.2 实测）。
    /// v29（审计 §3.1）：Cookie 组成改走 neteaseJarCookies（持久罐
    /// 打底 + 会话凭证覆盖），游客（session=nil）同样带罐出门、
    /// 响应 Set-Cookie 一律并入罐——日常读路即养罐，登录时罐已热。
    /// v52：host 可换（likelist 级联的「eapi移动」变体用
    /// interface.music.163.com 移动网关）；默认 interfacepc，
    /// 存量调用不传即原样。
    private func neteaseEAPIJSON(
        apiPath: String, payload: [String: Any],
        session: MusicSession?,
        host: String = "interfacepc.music.163.com"
    ) async -> [String: Any]? {
        guard apiPath.hasPrefix("/api/") else { return nil }
        let urlPath = String(apiPath.dropFirst("/api".count))
        guard let url = URL(
            string: "https://" + host + "/eapi" + urlPath
        ) else { return nil }
        let cookies = Self.neteaseJarCookies(session: session)
        // v47：喜欢取数绑定期给 payload 加逐发不同的 _juhe_ts。
        // 不破签：EAPI 的 md5 摘要在 NeteaseEAPI.params 内对最终
        // 明文 JSON 自洽重算，加字段后摘要随之更新；服务端解密
        // 后只读已知业务键，未知键忽略（考据见 V47-NOTES）。
        var payload = payload
        if Self.bustServerCache {
            payload["_juhe_ts"] = Self.juheBustTimestamp
        }
        guard let params = NeteaseEAPI.params(
            path: apiPath, payload: payload, headerBusiness: [:],
            deviceId: NeteaseDeviceID.current(),
            requestId: "\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))",
            cookies: cookies
        ) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue(NeteaseEAPI.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        let cookieHeader = LoginService.cookieHeader(from: cookies)
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = "params=\(params)".data(using: .utf8)
        // v34（ITEM 3）：硬超时 20 秒。此前没设 timeoutInterval，
        // URLRequest 默认 resource timeout 是 7 天——连接被对端
        // 挂住时请求永不返回，搜索组无限转圈（真机实证）。
        request.timeoutInterval = 20
        // v46：三喜欢槽取数期间（TaskLocal 绑定期）不走缓存，
        // 与 perform 同口径（见 bypassResponseCache 注释）。
        if Self.bypassResponseCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        // 注意：参数 session 是 MusicSession?，发请求必须走 self.session
        // （URLSession 属性），写错会编不过。
        let result: (Data, URLResponse)
        do {
            result = try await self.session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            lastNeteaseEAPIProblem = "请求超时"
            return nil
        } catch {
            lastNeteaseEAPIProblem = "网络错误：\(error.localizedDescription)"
            return nil
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else {
            lastNeteaseEAPIProblem = "无 HTTP 响应"
            return nil
        }
        // v29（审计 §3.1）：每发响应都并入持久罐（不限状态码，与
        // 安卓 transport 的 updateCookies 同款），游客调用也养罐。
        NeteaseCookieJar.capture(from: http)
        guard (200..<300).contains(http.statusCode) else {
            lastNeteaseEAPIProblem = "HTTP \(http.statusCode)"
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any] else {
            lastNeteaseEAPIProblem = "响应不是 JSON"
            return nil
        }
        lastNeteaseEAPIProblem = nil
        return json
    }

    /// v52：网易 WEAPI 直连通用口——与 neteaseEAPIJSON 同构的
    /// 失败口径（失败/非 2xx/非 JSON 返回 nil 并记
    /// lastNeteaseEAPIProblem），构造对齐 LoginService 的
    /// neteaseWEAPIRequest（v23 工作流 G 已实证形状）：URL =
    /// music.163.com/weapi + apiPath 去 "/api" 前缀，body =
    /// params=<WEAPI 密文>&encSecKey=<RSA hex>，csrf 取罐+
    /// 会话合并 Cookie 里的 __csrf，响应 Set-Cookie 照常入罐。
    /// 为 likelist 级联的 weapi 变体而加（Web 前端读喜欢 id
    /// 全集的真实叫法就是 /weapi/song/like/list，见 V48/V52
    /// -NOTES）；_juhe_ts 与绕缓存口径同 EAPI（WEAPI 明文里
    /// 加未知键、服务端只读业务键）。
    /// v53：URL query 补 csrf_token=<__csrf>（有才带）——真
    /// 实 Web 前端每发 weapi 都带，v52 只在加密明文里带。
    private func neteaseWEAPIJSON(
        apiPath: String, payload: [String: Any],
        session: MusicSession?
    ) async -> [String: Any]? {
        guard apiPath.hasPrefix("/api/") else { return nil }
        let urlPath = String(apiPath.dropFirst("/api".count))
        let cookies = Self.neteaseJarCookies(session: session)
        // v53：真实 Web 前端还会在 URL query 带 csrf_token=
        // <__csrf>（此前只有加密明文里有）——有 __csrf 就补
        // 上，与前端请求形状对齐（本函数唯一调用方是
        // likelist 的 weapi 变体）。
        var urlString = "https://music.163.com/weapi" + urlPath
        let csrf = cookies["__csrf"] ?? ""
        if !csrf.isEmpty {
            let csrfAllowed = CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "-._~"))
            let encoded = csrf.addingPercentEncoding(
                withAllowedCharacters: csrfAllowed
            ) ?? csrf
            urlString += "?csrf_token=" + encoded
        }
        guard let url = URL(string: urlString) else { return nil }
        var payload = payload
        if Self.bustServerCache {
            payload["_juhe_ts"] = Self.juheBustTimestamp
        }
        guard let pair = NeteaseWEAPI.params(
            payload: payload, csrf: cookies["__csrf"] ?? ""
        ) else {
            lastNeteaseEAPIProblem = "WEAPI 加密失败"
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "https://music.163.com/", forHTTPHeaderField: "Referer"
        )
        request.setValue(
            NeteaseEAPI.desktopUserAgent, forHTTPHeaderField: "User-Agent"
        )
        let cookieHeader = LoginService.cookieHeader(from: cookies)
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        let encodedParams = pair.params.addingPercentEncoding(
            withAllowedCharacters: allowed
        ) ?? pair.params
        request.httpBody = ("params=\(encodedParams)"
            + "&encSecKey=\(pair.encSecKey)").data(using: .utf8)
        request.timeoutInterval = 20
        if Self.bypassResponseCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        let result: (Data, URLResponse)
        do {
            result = try await self.session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            lastNeteaseEAPIProblem = "请求超时"
            return nil
        } catch {
            lastNeteaseEAPIProblem = "网络错误：\(error.localizedDescription)"
            return nil
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else {
            lastNeteaseEAPIProblem = "无 HTTP 响应"
            return nil
        }
        NeteaseCookieJar.capture(from: http)
        guard (200..<300).contains(http.statusCode) else {
            lastNeteaseEAPIProblem = "HTTP \(http.statusCode)"
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any] else {
            lastNeteaseEAPIProblem = "响应不是 JSON"
            return nil
        }
        lastNeteaseEAPIProblem = nil
        return json
    }

    /// v29（审计 §3.1）：网易请求的 Cookie 组成 = NeteaseCookieJar
    /// 持久罐打底 + 会话凭证覆盖（登录态是权威值，盖掉罐里同名旧
    /// 值）。游客（session=nil）只带罐——与安卓 gateway 的 session
    /// 罐同构：罐里既有平时浏览攒的，也有登录后回写的 MUSIC_U。
    private static func neteaseJarCookies(session: MusicSession?) -> [String: String] {
        var cookies = NeteaseCookieJar.all()
        for (name, value) in neteaseCookies(from: session?.credential) {
            cookies[name] = value
        }
        return cookies
    }

    /// 会话 Cookie 串 → 字典（并入 EAPI header 用；值里含 "=" 时保留
    /// 其余部分，与 LoginService 803 收 cookie 的拆法一致）。
    private static func neteaseCookies(from credential: String?) -> [String: String] {
        guard let credential, !credential.isEmpty else { return [:] }
        var cookies: [String: String] = [:]
        for pair in credential.components(separatedBy: ";") {
            let kv = pair.components(separatedBy: "=")
            if kv.count >= 2 {
                cookies[kv[0].trimmingCharacters(in: .whitespaces)] =
                    kv[1...].joined(separator: "=")
                        .trimmingCharacters(in: .whitespaces)
            }
        }
        return cookies
    }

    // MARK: - 歌词

    func fetchLyrics(song: Song) async throws -> String {
        // v83：酷狗歌词走 KugouClient（krcs 无授权口，LRC 文本
        // 直回，复用既有 LRC 解析）。空文本按其他源同口径抛
        // invalidResponse。
        // v140：汽水歌词随取流响应（SodaClient 内缓存 +
        // 逐字转 LRC），无独立接口。
        if song.source == .qishui {
            let session = SessionStore.shared.session(for: .qishui)
            let text = try await SodaClient.shared.lyrics(
                song: song, session: session)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty else {
                throw SourceError.invalidResponse
            }
            return text
        }
        if song.source == .kugouLite {
            let text = try await KugouLiteClient.shared
                .lyrics(song: song)
            guard !text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty else {
                throw SourceError.invalidResponse
            }
            return text
        }
        if song.source == .migu {
            let session = SessionStore.shared.session(for: .migu)
            let text = try await MiguClient.shared.lyrics(
                song: song, session: session)
            guard !text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty else {
                throw SourceError.invalidResponse
            }
            return text
        }
        if song.source == .kugou {
            let text = try await KugouClient.shared.lyrics(song: song)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty else {
                throw SourceError.invalidResponse
            }
            return text
        }

        // display_info.lyric_info，与 v87 前同路）。

        // v25（审计 F.2）：网易歌词改直连官方 EAPI /api/song/lyric
        // （安卓网关同款，游客可读），不再经中继 ncm/lyric（中继
        // 数据库故障）。响应 {lrc:{lyric:"..."}} 正是
        // SourceResponseDecoder.lyricText 既有的解包形状，转回
        // Data 复用同一解析路。
        if song.source == .netease {
            guard let json = await neteaseEAPIJSON(
                apiPath: "/api/song/lyric",
                payload: ["id": song.id, "lv": -1, "kv": -1, "tv": -1],
                session: nil
            ), let data = try? JSONSerialization.data(withJSONObject: json),
               let text = SourceResponseDecoder.lyricText(from: data, source: song.source),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw SourceError.invalidResponse
            }
            return text
        }
        let request = try SourceEndpoints.lyricsRequest(song: song, config: config)
        let data = try await perform(request)
        // QQ 歌词接口返回 JSON（含 base64 的 lyric 字段）；网易走中继的 lyric 文本。
        // 两种都按“能解出 LRC 文本就返回，否则抛 invalidResponse”处理。
        if let text = SourceResponseDecoder.lyricText(from: data, source: song.source),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        throw SourceError.invalidResponse
    }

    // MARK: - 推荐

    func recommendations(
        source: MusicSource, session: MusicSession?
    ) async throws -> [RecommendationSection] {
        // v21：QQ 已登录走用户数据区（每日推荐 + 我喜欢）；未登录仍抛
        // notConfigured 走本地兜底（RecommendationsService 会给出诊断文案）。
        if source == .qq, let session {
            return await qqUserSections(session: session).sections
        }
        // v25（审计 F.2）：网易新歌速递改直连官方 EAPI
        // /api/personalized/newsong（安卓网关同款），不再经中继
        // ncm/personalized/newsong（中继数据库故障）。响应
        // {result:[{song:{...}}]} 与既有解码器兼容。
        if source == .netease {
            guard let json = await neteaseEAPIJSON(
                apiPath: "/api/personalized/newsong",
                payload: [:], session: session
            ), let data = try? JSONSerialization.data(withJSONObject: json)
            else {
                throw SourceError.invalidResponse
            }
            return try SearchResponseDecoder.recommendationSections(
                from: data, source: source
            )
        }
        // v140：汽水推荐（每日推荐 feed/song-tab + 推荐
        // 歌单 discover）走 SodaClient；未登录抛
        // notConfigured 走本地兜底（同 QQ 口径）。首页
        // 推荐浮窗数据走 homeFeed 槽位，本路为兜底面。
        if source == .qishui {
            guard let session else {
                throw SourceError.notConfigured(
                    "汽水音乐未登录，登录后显示推荐")
            }
            var sections: [RecommendationSection] = []
            let daily = await sodaDailySongs(session: session)
            if !daily.songs.isEmpty {
                sections.append(RecommendationSection(
                    title: "每日推荐",
                    items: daily.songs.map {
                        RecommendationItem(
                            title: $0.title, subtitle: $0.artist,
                            song: $0, keyword: nil)
                    }))
            }
            let playlists = await sodaRecommendedPlaylists(
                session: session)
            if !playlists.items.isEmpty {
                sections.append(RecommendationSection(
                    title: "推荐歌单", items: playlists.items))
            }
            return sections
        }
        // v147：第三方平台不展示推荐（用户定版）。
        if source == .kugouLite || source == .migu {
            return []
        }
        let request = try SourceEndpoints.recommendationsRequest(source: source, config: config)
        let data = try await perform(request)
        return try SearchResponseDecoder.recommendationSections(from: data, source: source)
    }

    // MARK: - QQ 用户数据（v21，每日推荐 + 我喜欢）

    /// 安卓 dailySongs + likedSongs 的 iOS 镜像：两项各自独立成败，
    /// 结果区按 [每日推荐, 我喜欢] 顺序组装，诊断逐项写明成败与原因。
    func qqUserSections(
        session: MusicSession
    ) async -> (sections: [RecommendationSection], diagnostic: String) {
        var sections: [RecommendationSection] = []
        var lines: [String] = []
        let daily = await qqDailySongs(session: session)
        lines.append(daily.diagnostic)
        if !daily.songs.isEmpty {
            sections.append(RecommendationSection(
                title: "每日推荐",
                items: daily.songs.map {
                    RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
                }
            ))
        }
        let liked = await qqLikedSongs(session: session)
        lines.append(liked.diagnostic)
        if !liked.songs.isEmpty {
            sections.append(RecommendationSection(
                title: "我喜欢",
                items: liked.songs.map {
                    RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
                }
            ))
        }
        return (sections, lines.joined(separator: "；"))
    }


    /// v36（ITEM P2）：homeFeed 并发槽位与结果。
    private enum HomeSlotID: Hashable {
        case qqDaily, neDaily, qqPlaylists, nePlaylists
        case neLibrary, cloud, qqLiked, kgLiked
        case kgDaily, kgPlaylists
        case sqLiked, sqDaily, sqPlaylists
        case kglLiked, mgLiked
    }

    private enum HomeSlotValue {
        case songs([Song])
        case items([RecommendationItem])
        case library(liked: [Song], collected: [RecommendationItem])
        case cloud(songs: [Song], failure: String?)
    }

    private struct HomeSlotResult {
        var id: HomeSlotID
        var value: HomeSlotValue

        var diagnostic: String
        var failed: Bool
    }

    /// v36（ITEM P2）：各槽上次好数据快照（账号键不匹配整份不用）。
    private struct HomeFeedLastGood {
        var accountKey: String?
        var qqDaily: [Song]?
        var neDaily: [Song]?
        var qqPlaylists: [RecommendationItem]?
        var nePlaylists: [RecommendationItem]?
        var neLiked: [Song]?
        var cloud: [Song]?
        var qqLiked: [Song]?
        var kgLiked: [Song]?
        var kgDaily: [Song]?
        var kgPlaylists: [RecommendationItem]?
        var sqLiked: [Song]?
        var sqDaily: [Song]?
        var sqPlaylists: [RecommendationItem]?
        var kglLiked: [Song]?
        var mgLiked: [Song]?
    }

    /// v36（ITEM P2）：槽内取数 + 失败自动重试一次。只重试网络类
    /// 失败：诊断含登录/会话/过期/encryptUin 字样的（凭据类，重试
    /// 必再败）、以及任务已取消的（调用方不会发布本次结果），都
    /// 不重试。第二次仍失败时保留第二次的诊断（更新鲜）。
    private static func homeAttempt<Value>(
        _ fetch: () async -> (Value, String),
        isFailed: (Value, String) -> Bool
    ) async -> (value: Value, diagnostic: String, failed: Bool) {
        let first = await fetch()
        guard isFailed(first.0, first.1), !Task.isCancelled else {
            return (first.0, first.1, isFailed(first.0, first.1))
        }
        let diagnostic = first.1
        let nonRetryable = ["登录", "会话", "过期", "encryptUin", "已取消"]
            .contains { diagnostic.contains($0) }
        guard !nonRetryable else { return (first.0, first.1, true) }
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard !Task.isCancelled else { return (first.0, first.1, true) }
        let second = await fetch()
        return (second.0, second.1, isFailed(second.0, second.1))
    }


    /// 首页三区：每日推荐 / 推荐歌单（两区正文不渲染、收进英雄区
    /// 「推荐」浮窗）/ 收藏歌曲（三平台喜欢按收藏时间交错合并）。
    /// v28（用户 11-29 11:33）：「收藏歌单」分区整个取消——v26 的
    /// 首页区撤销，各平台收藏歌单接口保留在客户端、不再往首页接。
    /// 每项自带来源（song/playlist 的 source），视图层据此打标签。
    /// 需登录而未登录的平台在对应区放占位行明示，不拿别的内容冒充。
    func homeFeed(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?,
        onLiked: ((RecommendationSection, [String]) -> Void)? = nil
    ) async -> (sections: [RecommendationSection], diagnostic: String,
                slotStatus: [String: LikedSlotStatus]) {
        // v59：本程起点——收尾按它过滤收敛状态（slotStatusSnapshot）。
        let fetchStart = Date()
        // v36（ITEM P2）：编排重做。旧版 8 个请求全串行（总时长 =
        // 各项之和）且整链挂在同一个任务里：触发方（.task /
        // .refreshable / sessions 变更通知）一取消，链上每一发后续
        // 请求立刻以 URLError.cancelled 收场——QQ 侧文案「已取消」、
        // 网易侧被 EAPI 助手映射成「网络错误 / 未返回数据」，一整
        // 面失败墙 + 各源计数清零被照单发布（2026-11-29 录屏实证）。
        // 现改为：① 八个槽位并发（task group），单槽失败互不连坐；
        // ② 网络类失败在槽内自动重试一次（登录/会话/过期类不重试，
        //    重试前查 Task.isCancelled）；③ 槽失败时组装阶段回退该
        //    槽上次好数据（按账号键隔离），计数不再被一次抖动清零，
        //    诊断行加注「已保留上次数据」；④ 云盘商店只在拉取成功
        //    时整份替换，失败不动商店歌曲（仅商店为空时记原因），
        //    徽标计数与合并列表里的云盘歌永远同源同数。
        let accountKey = RecommendationsService.accountKey(
            qq: qqSession, netease: neteaseSession, kugou: kugouSession
        )
        // v128：无酷狗会话时槽位根本不建，跳过必写探针
        // （同步跑过设置页两行必有内容，不再「暂无记录」）。
        if kugouSession == nil {
            KugouClient.shared.noteSyncSlotProbe("skip nosession")
        }
        // v140：汽水会话内部取（不改 homeFeed 签名，
        // 调用方零改动）；无会话跳过必写 sq 探针。
        let sodaSession = SessionStore.shared.session(for: .qishui)
        if sodaSession == nil {
            SodaClient.shared.noteSyncSlotProbe("skip nosession")
        }
        // v147：第三方平台会话内部取（只收藏槽，无推荐槽）。
        let kglSession = SessionStore.shared.session(for: .kugouLite)
        if kglSession == nil {
            KugouLiteClient.shared.noteSyncSlotProbe("skip nosession")
        }
        let mgSession = SessionStore.shared.session(for: .migu)
        if mgSession == nil {
            MiguClient.shared.noteSyncSlotProbe("skip nosession")
        }
        if homeLastGood.accountKey != accountKey {
            homeLastGood = HomeFeedLastGood()
            homeLastGood.accountKey = accountKey
        }

        // ---- 并发拉取（子任务只取数 + 判定成败，不碰组装状态） ----
        var results: [HomeSlotID: HomeSlotResult] = [:]
        await withTaskGroup(of: HomeSlotResult.self) { group in
            if let qqSession {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.qqDailySongs(session: qqSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .qqDaily, value: .songs(r.value),
                        diagnostic: "QQ " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.qqRecommendedPlaylists(session: qqSession)
                          return (x.items, x.diagnostic) },
                        isFailed: { items, diag in
                            items.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .qqPlaylists, value: .items(r.value),
                        diagnostic: "QQ " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.qqLikedSongs(session: qqSession)
                                      }
                              }
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .qqLiked, value: .songs(r.value),
                        diagnostic: "QQ " + r.diagnostic, failed: r.failed)
                }
            }
            if let neteaseSession {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.neteaseDailySongs(session: neteaseSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .neDaily, value: .songs(r.value),
                        diagnostic: "网易 " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.neteaseRecommendedPlaylists(session: neteaseSession)
                          return (x.items, x.diagnostic) },
                        isFailed: { items, diag in
                            items.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .nePlaylists, value: .items(r.value),
                        diagnostic: "网易 " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.neteaseLibrary(session: neteaseSession)
                                      }
                              }
                          return ((x.likedSongs, x.likedDiagnostic,
                                   x.collectedItems, x.collectedDiagnostic),
                                  x.likedDiagnostic) },
                        isFailed: { _, diag in diag.contains("失败") }
                    )
                    return HomeSlotResult(
                        id: .neLibrary,
                        value: .library(liked: r.value.0,
                                        collected: r.value.2),
                        diagnostic: "网易 " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.neteaseCloudSongs(session: neteaseSession)
                          return ((x.songs, x.failure),
                                  x.failure ?? "云盘成功：\(x.songs.count) 首") },
                        isFailed: { value, _ in value.1 != nil }
                    )
                    return HomeSlotResult(
                        id: .cloud,
                        value: .cloud(songs: r.value.0, failure: r.value.1),
                        diagnostic: "网易 " + r.diagnostic, failed: r.failed)
                }
            }

            if let kugouSession {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.kugouLikedSongs(session: kugouSession)
                                      }
                              }
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .kgLiked, value: .songs(r.value),
                        diagnostic: "酷狗 " + r.diagnostic, failed: r.failed)
                }
                // v134：酷狗推荐两槽（每日推荐/推荐歌单），
                // 与网易/QQ 同级并发；失败不占位不报错，
                // 组装时无内容不建板块（视图层判定）。
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.kugouDailySongs(session: kugouSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .kgDaily, value: .songs(r.value),
                        diagnostic: "酷狗 " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.kugouRecommendedPlaylists(session: kugouSession)
                          return (x.items, x.diagnostic) },
                        isFailed: { items, diag in
                            items.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .kgPlaylists, value: .items(r.value),
                        diagnostic: "酷狗 " + r.diagnostic, failed: r.failed)
                }
            }
            if let sodaSession {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.sodaLikedSongs(session: sodaSession)
                                      }
                              }
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .sqLiked, value: .songs(r.value),
                        diagnostic: "汽水 " + r.diagnostic, failed: r.failed)
                }
                // v140：汽水推荐两槽（每日推荐/推荐歌单），
                // 与酷狗同级并发；未登录/失败不占位，
                // 视图层无内容不建板块。
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.sodaDailySongs(session: sodaSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .sqDaily, value: .songs(r.value),
                        diagnostic: "汽水 " + r.diagnostic, failed: r.failed)
                }
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.sodaRecommendedPlaylists(session: sodaSession)
                          return (x.items, x.diagnostic) },
                        isFailed: { items, diag in
                            items.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .sqPlaylists, value: .items(r.value),
                        diagnostic: "汽水 " + r.diagnostic, failed: r.failed)
                }
            }
            if let kglSession {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.kugouLiteLikedSongs(session: kglSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .kglLiked, value: .songs(r.value),
                        diagnostic: "酷狗概念版 " + r.diagnostic, failed: r.failed)
                }
            }
            if let mgSession {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.miguLikedSongs(session: mgSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .mgLiked, value: .songs(r.value),
                        diagnostic: "咪咕 " + r.diagnostic, failed: r.failed)
                }
            }
            // v57：收藏先行——喜欢相关槽（qqLiked / neLibrary +
            // cloud / kgLiked）齐了就先组装收藏分区回调一次，
            // 不等每日推荐/推荐歌单等慢槽。组装走与最终组装
            // 同一个 assembleLikedSection（同一 results、写入
            // 都是 results 的纯函数，最终组装再调一次结果一致）。
            var likedFired = false
            for await result in group {
                results[result.id] = result
                if let onLiked, !likedFired {
                    let ready = (qqSession == nil
                        || results[.qqLiked] != nil)
                        && (neteaseSession == nil
                            || (results[.neLibrary] != nil
                                && results[.cloud] != nil))
                        && (kugouSession == nil
                            || results[.kgLiked] != nil)
                        && (sodaSession == nil
                            || results[.sqLiked] != nil)
                        && (kglSession == nil
                            || results[.kglLiked] != nil)
                        && (mgSession == nil
                            || results[.mgLiked] != nil)
                    let anyLikedSession = qqSession != nil
                        || neteaseSession != nil
                        || kugouSession != nil
                        || sodaSession != nil
                        || kglSession != nil
                        || mgSession != nil
                    if ready, anyLikedSession {
                        likedFired = true
                        let assembled = assembleLikedSection(
                            results: results, qqSession: qqSession,
                            neteaseSession: neteaseSession,
                            kugouSession: kugouSession,
                            sodaSession: sodaSession,
                            kglSession: kglSession,
                            mgSession: mgSession
                        )
                        onLiked(
                            assembled.section,
                            assembled.likedDiagnostics
                        )
                    }
                }
            }
        }

        // ---- 组装（单点顺序执行） ----
        // 诊断行顺序与旧版一致（QQ 每日 → 网易 每日 → QQ 歌单 →

        // 与各槽完成顺序无关；未登录的源不产生诊断行（同旧版）。
        var diagnostics: [String] = []

        var qqDailyList: [Song] = []
        if qqSession != nil, let r = results[.qqDaily],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.qqDaily {
                qqDailyList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                qqDailyList = songs
                if !r.failed { homeLastGood.qqDaily = songs }
                diagnostics.append(r.diagnostic)
            }
        }
        var neDailyList: [Song] = []
        if neteaseSession != nil, let r = results[.neDaily],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.neDaily {
                neDailyList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                neDailyList = songs
                if !r.failed { homeLastGood.neDaily = songs }
                diagnostics.append(r.diagnostic)
            }
        }
        var qqPlaylistList: [RecommendationItem] = []
        if qqSession != nil, let r = results[.qqPlaylists],
           case .items(let items) = r.value {
            if r.failed, let good = homeLastGood.qqPlaylists {
                qqPlaylistList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                qqPlaylistList = items
                if !r.failed { homeLastGood.qqPlaylists = items }
                diagnostics.append(r.diagnostic)
            }
        }
        var nePlaylistList: [RecommendationItem] = []
        var nePlaylistsRawDiagnostic = ""
        if neteaseSession != nil, let r = results[.nePlaylists],
           case .items(let items) = r.value {
            nePlaylistsRawDiagnostic = String(
                r.diagnostic.dropFirst("网易 ".count))
            if r.failed, let good = homeLastGood.nePlaylists {
                nePlaylistList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                nePlaylistList = items
                if !r.failed { homeLastGood.nePlaylists = items }
                diagnostics.append(r.diagnostic)
            }
        }
        // v57：云盘 + 三喜欢槽组装走 assembleLikedSection（与
        // 先行回调共用同一份实现）；诊断追加序与旧版一致（云盘

        var kgDailyList: [Song] = []
        if kugouSession != nil, let r = results[.kgDaily],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.kgDaily {
                kgDailyList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                kgDailyList = songs
                if !r.failed { homeLastGood.kgDaily = songs }
                diagnostics.append(r.diagnostic)
            }
        }
        var kgPlaylistList: [RecommendationItem] = []
        if kugouSession != nil, let r = results[.kgPlaylists],
           case .items(let items) = r.value {
            if r.failed, let good = homeLastGood.kgPlaylists {
                kgPlaylistList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                kgPlaylistList = items
                if !r.failed { homeLastGood.kgPlaylists = items }
                diagnostics.append(r.diagnostic)
            }
        }
        var sqDailyList: [Song] = []
        if sodaSession != nil, let r = results[.sqDaily],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.sqDaily {
                sqDailyList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                sqDailyList = songs
                if !r.failed { homeLastGood.sqDaily = songs }
                diagnostics.append(r.diagnostic)
            }
        }
        var sqPlaylistList: [RecommendationItem] = []
        if sodaSession != nil, let r = results[.sqPlaylists],
           case .items(let items) = r.value {
            if r.failed, let good = homeLastGood.sqPlaylists {
                sqPlaylistList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                sqPlaylistList = items
                if !r.failed { homeLastGood.sqPlaylists = items }
                diagnostics.append(r.diagnostic)
            }
        }
        let likedAssembled = assembleLikedSection(
            results: results, qqSession: qqSession,
            neteaseSession: neteaseSession,
            kugouSession: kugouSession,
            sodaSession: sodaSession,
            kglSession: kglSession,
            mgSession: mgSession
        )
        diagnostics.append(contentsOf: likedAssembled.diagnostics)

        // 每日推荐
        var dailyItems: [RecommendationItem] = []
        if qqSession != nil {
            dailyItems += qqDailyList.map {
                RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
            }
        } else {
            dailyItems.append(Self.loginPlaceholder(source: .qq, area: "每日推荐"))
        }
        if neteaseSession != nil {
            dailyItems += neDailyList.map {
                RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
            }
        } else {
            dailyItems.append(Self.loginPlaceholder(source: .netease, area: "每日推荐"))
        }

        // v134：酷狗每日推荐并入（顺序网易/QQ 后；
        // 未登录/失败不占位，视图层无内容不建板块）。
        if kugouSession != nil {
            dailyItems += kgDailyList.map {
                RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
            }
        }
        // v140：汽水每日推荐并入（未登录/失败不占位）。
        if sodaSession != nil {
            dailyItems += sqDailyList.map {
                RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
            }
        }

        // 推荐歌单
        var playlistItems: [RecommendationItem] = []
        if qqSession != nil {
            playlistItems += qqPlaylistList
        } else {
            playlistItems.append(Self.loginPlaceholder(source: .qq, area: "推荐歌单"))
        }
        if neteaseSession != nil {
            playlistItems += nePlaylistList
            // v35（ITEM E）：拉空时在该区留一行真实原因小字，
            // 不许只剩标题底下空白（浮窗按占位行渲染本项）。
            if nePlaylistList.isEmpty {
                playlistItems.append(RecommendationItem(
                    title: "推荐歌单（网易云音乐）",
                    subtitle: nePlaylistsRawDiagnostic,
                    song: nil, keyword: nil, playlist: nil,
                    isPlaceholder: true,
                    sourceTag: MusicSource.netease.displayName
                ))
            }
        } else {
            // v26（审计 §3/E2）：recommend/resource 按设计要登录
            // （游客实测 code=301「未登录」，个性化推荐按账号生成），
            // 未登录时给「登录网易云后显示」占位、不再报失败诊断。
            playlistItems.append(RecommendationItem(
                title: "推荐歌单（网易云音乐）",
                subtitle: "登录网易云后显示",
                song: nil, keyword: nil, playlist: nil,
                isPlaceholder: true, sourceTag: MusicSource.netease.displayName
            ))
        }

        if kugouSession != nil {
            playlistItems += kgPlaylistList
        }
        if sodaSession != nil {
            playlistItems += sqPlaylistList
        }

        // v28（用户 11-29 11:33）：首页分区只剩三区——每日推荐 /
        // 推荐歌单（正文不渲染、收进英雄区「推荐」浮窗）/ 收藏歌曲。
        // 「收藏歌单」分区整个取消（v26 的首页区撤销；各平台收藏
        // 歌单接口保留在客户端，不再往首页接）。收藏分区由
        // assembleLikedSection 组装（见 likedAssembled）。
        let sections = [
            RecommendationSection(title: "每日推荐", items: dailyItems),
            RecommendationSection(title: "推荐歌单", items: playlistItems),
            likedAssembled.section,
        ]
        // v59：回带本程四喜欢槽的收敛对账（没会话的槽不入表）。
        var statusSlots: [String] = []
        if qqSession != nil { statusSlots.append("qq") }
        if neteaseSession != nil { statusSlots.append("ne") }
        if kugouSession != nil { statusSlots.append("kg") }
        if sodaSession != nil { statusSlots.append("sq") }
        if kglSession != nil { statusSlots.append("kgl") }
        if mgSession != nil { statusSlots.append("mg") }
        return (sections, diagnostics.joined(separator: "；"),
                slotStatusSnapshot(since: fetchStart, slots: statusSlots))
    }

    /// v57：收藏分区组装（homeFeed 先行回调与最终组装共用）——
    /// 云盘解析（成功整份替换商店 / 失败回退上次好数据、从未
    /// 成功才记失败原因）+ 三喜欢槽各自成列（失败回退上次好
    /// 数据）→ 按收藏时间交错合并（mergeFavoritesByTime）。

    /// 喜欢?]（与 homeFeed 旧组装追加序一致，QQ 行已带「分区
    /// S 首」第三段计数）；likedDiagnostics = 只含三喜欢行，
    /// 供先行回调并进既有诊断串（mergingLikedDiagnostics 按
    /// 前缀替换）。本函数对 homeLastGood / 云盘商店的写入都是
    /// 入参 results 的纯函数：同一 results 调两次结果一致，
    /// 先行一发不会污染最终组装。
    private func assembleLikedSection(
        results: [HomeSlotID: HomeSlotResult],
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?,
        sodaSession: MusicSession?,
        kglSession: MusicSession? = nil,
        mgSession: MusicSession? = nil
    ) -> (section: RecommendationSection, diagnostics: [String],
          likedDiagnostics: [String]) {
        var diagnostics: [String] = []
        var likedDiagnostics: [String] = []
        // 云盘：成功才整份替换商店；失败回退上次好数据且不动商店
        // （商店里正是同一份歌，徽标计数与合并列表同源）；从未成功
        // 过才把失败原因记进商店（歌曲仍为空，云盘页能看到原因）。
        var neCloudSongs: [Song] = []
        if neteaseSession != nil, let r = results[.cloud],
           case .cloud(let songs, let failure) = r.value {
            if failure == nil {
                neCloudSongs = songs
                homeLastGood.cloud = songs
                NeteaseCloudStore.shared.replace(
                    songs: songs, failure: nil
                )
                diagnostics.append(r.diagnostic)
            } else if let good = homeLastGood.cloud {
                neCloudSongs = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                NeteaseCloudStore.shared.noteFailure(failure)
                diagnostics.append(r.diagnostic)
            }
        }
        var qqLikedList: [Song] = []
        // v40（ITEM Q2）：QQ 我喜欢诊断在本组装 diagnostics 里的
        // 下标，合并分区建好后把第三段计数「分区 S 首」原地追加
        // 到这一条（likedDiagnostics 里同步追加）。
        var qqLikedDiagIndex: Int?
        // v102：本轮 QQ 是否新鲜成功（打戳清理口径，非失
        // 败回退才为真）。
        var qqLikedFresh = false
        if qqSession != nil, let r = results[.qqLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.qqLiked {
                qqLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                qqLikedList = songs
                if !r.failed { homeLastGood.qqLiked = songs }
                qqLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            qqLikedDiagIndex = diagnostics.count - 1
        }
        var neLikedList: [Song] = []
        var neLikedDiagIndex: Int?
        // v102：本轮网易是否新鲜成功（打戳清理口径）。
        var neLikedFresh = false
        if neteaseSession != nil, let r = results[.neLibrary],
           case .library(let liked, _) = r.value {
            var likedList = liked
            if r.failed, let good = homeLastGood.neLiked {
                likedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                if !r.failed { homeLastGood.neLiked = liked }
                neLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            neLikedDiagIndex = diagnostics.count - 1
            // v35（ITEM K）：云盘歌并入网易列一起参与合并排序。
            neLikedList = likedList + neCloudSongs
        }
        var kgLikedList: [Song] = []
        var kgLikedDiagIndex: Int?
        // v102：本轮酷狗是否新鲜成功（打戳清理口径）。
        var kgLikedFresh = false
        if kugouSession != nil, let r = results[.kgLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.kgLiked {
                kgLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                kgLikedList = songs
                if !r.failed { homeLastGood.kgLiked = songs }
                kgLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            kgLikedDiagIndex = diagnostics.count - 1
        }
        // v140：汽水我喜欢列（失败回退上次好数据，
        // 口径同酷狗列）。
        var sqLikedList: [Song] = []
        var sqLikedDiagIndex: Int?
        var sqLikedFresh = false
        if sodaSession != nil, let r = results[.sqLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.sqLiked {
                sqLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                sqLikedList = songs
                if !r.failed { homeLastGood.sqLiked = songs }
                sqLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            sqLikedDiagIndex = diagnostics.count - 1
        }
        // v147：第三方两列（失败回退上次好数据，未登录
        // 不占位）。
        var kglLikedList: [Song] = []
        var kglLikedDiagIndex: Int?
        var kglLikedFresh = false
        if kglSession != nil, let r = results[.kglLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.kglLiked {
                kglLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                kglLikedList = songs
                if !r.failed { homeLastGood.kglLiked = songs }
                kglLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            kglLikedDiagIndex = diagnostics.count - 1
        }
        var mgLikedList: [Song] = []
        var mgLikedDiagIndex: Int?
        var mgLikedFresh = false
        if mgSession != nil, let r = results[.mgLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.mgLiked {
                mgLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                mgLikedList = songs
                if !r.failed { homeLastGood.mgLiked = songs }
                mgLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            mgLikedDiagIndex = diagnostics.count - 1
        }

        // 收藏歌曲：四平台先各自成列，再按收藏时间交错合并
        // （v28，用户 11-29 11:33：对标安卓 FavoriteTime——按各条目
        // favoriteTime 降序、新收藏在前；拿不到时间的条目以该平台
        // 列表自身顺序兜底，见 mergeFavoritesByTime）。
        // 显示上限 60 项，完整列表放 allSongs 供「全部 >」。
        var likedItems: [RecommendationItem] = []
        if qqSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .qq, area: "收藏歌曲"))
        }
        if neteaseSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .netease, area: "收藏歌曲"))
        }

        if kugouSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .kugou, area: "收藏歌曲"))
        }
        if sodaSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .qishui, area: "收藏歌曲"))
        }
        // v102：首次见面打戳——定稿后、合并前给无真实时
        // 间的条目读戳/打戳（戳只活在喂合并的副本里，见
        // applyFirstSeenStamps）；本轮 QQ 是否用了预存戳
        // 供诊断行拼「 打戳排序」。
        let firstSeen = Self.applyFirstSeenStamps(
            lists: [qqLikedList, neLikedList,
                    kgLikedList, sqLikedList,
                    kglLikedList, mgLikedList],
            fresh: [qqLikedFresh, neLikedFresh,
                    kgLikedFresh, sqLikedFresh,
                    kglLikedFresh, mgLikedFresh])
        let qqStampUsed = firstSeen.stampUsed.first ?? false
        let mergedLikedSongs = Self.mergeFavoritesByTime(
            firstSeen.lists
        )
        // v65（任务一追加①）：待定过滤发布——本组装与
        // likedOnlyFeed 组装是所有发布路（全量 / 先行 /
        // 重验 / 分槽 / 收敛）的共同漏斗：待定删除的歌
        // 即使本拉仍含它也滤掉（手动刷新绝不刷回），待
        // 定收藏的歌即使本拉还没有也并回头部保持在列。
        let likedSongs = Self.applyQQPendingFilter(
            to: mergedLikedSongs)
        likedItems += likedSongs.prefix(60).map {
            RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
        }
        // v63（任务二③）：QQ 写段提前到本行一切追加段之首
        // （分区/时戳/估时之前）——v62 时写段排在最末，复查
        // 结论又比写参晚约 6–15 秒才落探针，组装空窗里截的
        // 图只见写参不见结论（详见 V63-NOTES 排查节）。段
        // 内序：复查结论（覆盖槽、最新一条）→ 重试结论 →
        // 逐试参数账。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.qqVerifyProbeSuffix()
            diagnostics[idx] += Self.qqWriteProbeSuffix()
            diagnostics[idx] += Self.qqWriteParamProbeSuffix()
        }
        // v65（任务一追加③）：待定计数在诊断行可见。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx),
           Self.qqPendingCount() > 0 {
            diagnostics[idx] += " 待定\(Self.qqPendingCount())"
        }
        // v40（ITEM Q2）：第三段计数——合并分区里 QQ 歌的实际
        // 条数，追加到先前记下的 QQ 我喜欢诊断条（原地改写）。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            let inSection = likedSongs.filter { $0.source == .qq }.count
            diagnostics[idx] += "（分区 \(inSection) 首）"
        }
        // v58（任务二审计）：四平台时间戳覆盖率追加到各自
        // 喜欢诊断行尾（赶在 likedDiagnostics 过滤之前）。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(qqLikedList)
        }
        if let idx = neLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.neteaseTimeCoverage(neLikedList)
        }

        if let idx = kgLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(kgLikedList)
        }
        if let idx = sqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(sqLikedList)
        }
        if let idx = kglLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(kglLikedList)
        }
        if let idx = mgLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(mgLikedList)
        }
        // v60（任务四）：含名次估算时间的平台行尾拼「估时排序」。
        // v89：酷狗条目带真实 addtime，正常全覆盖、不拼估时标记。
        let mergeLists = [qqLikedList, neLikedList,
                          kgLikedList, sqLikedList,
                          kglLikedList, mgLikedList]
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            // v102：本轮 QQ 有条目按预存戳排序时拼「 打戳
            // 排序」并取代估时标记（两标记互斥，一眼定本
            // 轮 QQ 排序体制）；无预存戳维持估时口径。
            diagnostics[idx] += qqStampUsed
                ? " 打戳排序"
                : Self.estimateSortMarker(
                    lists: mergeLists, index: 0)
        }
        if let idx = neLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 1)
        }

        if let idx = kgLikedDiagIndex, diagnostics.indices.contains(idx) {
            // v140：lists 现四列，酷狗下标 2（此前传 3
            // 越界恒空标记）；汽水下标 3。
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 2)
        }
        if let idx = sqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 3)
        }
        if let idx = kglLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 4)
        }
        if let idx = mgLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 5)
        }
        // （QQ 写段已前移到分区段之前，见上方 v63 注。）
        likedDiagnostics = diagnostics.filter {
            $0.hasPrefix("QQ 我喜欢") || $0.hasPrefix("网易 我喜欢")
                || $0.hasPrefix("酷狗 我喜欢")
                || $0.hasPrefix("汽水 我喜欢")
                || $0.hasPrefix("酷狗概念版 我喜欢")
                || $0.hasPrefix("咪咕 我喜欢")
        }
        let section = RecommendationSection(
            title: "收藏歌曲", items: likedItems,
            allSongs: likedSongs.isEmpty ? nil : likedSongs
        )
        return (section, diagnostics, likedDiagnostics)
    }

    /// v43（ITEM W2）：前台重验专用——只并发三喜欢槽（QQ 我喜欢 /

    /// 与 homeFeed 同口径（共用 homeAttempt / homeLastGood、同一
    /// 账号键隔离）；云盘不重拉，调用方传的上次快照并入网易列
    /// （同 homeFeed ITEM K 的组装）。产出新的「收藏歌曲」分区与
    /// 三槽诊断（QQ 行带分区计数回填，同 homeFeed）。任一已登录
    /// 槽失败且无上次好数据 → anySuccess=false，调用方保持现状
    /// 不发布，绝不拿带洞的结果覆盖好列表。
    /// v57：onlySlot 非空时只并发该槽一个任务，其余槽在组装段
    /// 用 carried 的当前已发布列顶上（不发请求、不产诊断、
    /// 不算洞）；anySuccess 只由被拉槽决定。
    func likedOnlyFeed(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?,
        cloudSongs: [Song],
        onlySlot: String? = nil, carried: [String: [Song]] = [:]
    ) async -> (section: RecommendationSection,
                likedDiagnostics: [String], anySuccess: Bool,
                slotStatus: [String: LikedSlotStatus]) {
        // v59：本程起点——收尾按它过滤收敛状态（只认本程真拉
        // 过的槽；carried 槽不入表）。
        let fetchStart = Date()
        let accountKey = RecommendationsService.accountKey(
            qq: qqSession, netease: neteaseSession, kugou: kugouSession
        )
        // v128：无酷狗会话时槽位根本不建，跳过必写探针
        // （同步跑过设置页两行必有内容，不再「暂无记录」）。
        if kugouSession == nil {
            KugouClient.shared.noteSyncSlotProbe("skip nosession")
        }
        // v140：汽水会话内部取（签名不变）。
        let sodaSession = SessionStore.shared.session(for: .qishui)
        if sodaSession == nil {
            SodaClient.shared.noteSyncSlotProbe("skip nosession")
        }
        // v147：第三方平台会话内部取（只收藏槽，无推荐槽）。
        let kglSession = SessionStore.shared.session(for: .kugouLite)
        if kglSession == nil {
            KugouLiteClient.shared.noteSyncSlotProbe("skip nosession")
        }
        let mgSession = SessionStore.shared.session(for: .migu)
        if mgSession == nil {
            MiguClient.shared.noteSyncSlotProbe("skip nosession")
        }
        if homeLastGood.accountKey != accountKey {
            homeLastGood = HomeFeedLastGood()
            homeLastGood.accountKey = accountKey
        }
        var results: [HomeSlotID: HomeSlotResult] = [:]
        await withTaskGroup(of: HomeSlotResult.self) { group in
            if let qqSession, onlySlot == nil || onlySlot == "qq" {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.qqLikedSongs(session: qqSession)
                                      }
                              }
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .qqLiked, value: .songs(r.value),
                        diagnostic: "QQ " + r.diagnostic, failed: r.failed)
                }
            }
            if let neteaseSession, onlySlot == nil || onlySlot == "ne" {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.neteaseLibrary(session: neteaseSession)
                                      }
                              }
                          return ((x.likedSongs, x.likedDiagnostic,
                                   x.collectedItems, x.collectedDiagnostic),
                                  x.likedDiagnostic) },
                        isFailed: { _, diag in diag.contains("失败") }
                    )
                    return HomeSlotResult(
                        id: .neLibrary,
                        value: .library(liked: r.value.0,
                                        collected: r.value.2),
                        diagnostic: "网易 " + r.diagnostic, failed: r.failed)
                }
            }

            if let kugouSession, onlySlot == nil || onlySlot == "kg" {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.kugouLikedSongs(session: kugouSession)
                                      }
                              }
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .kgLiked, value: .songs(r.value),
                        diagnostic: "酷狗 " + r.diagnostic, failed: r.failed)
                }
            }
            if let sodaSession, onlySlot == nil || onlySlot == "sq" {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await Self.$bypassResponseCache
                              .withValue(true) {
                                  await Self.$bustServerCache
                                      .withValue(true) {
                                          await self.sodaLikedSongs(session: sodaSession)
                                      }
                              }
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .sqLiked, value: .songs(r.value),
                        diagnostic: "汽水 " + r.diagnostic, failed: r.failed)
                }
            }
            if let kglSession, onlySlot == nil || onlySlot == "kgl" {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.kugouLiteLikedSongs(session: kglSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .kglLiked, value: .songs(r.value),
                        diagnostic: "酷狗概念版 " + r.diagnostic, failed: r.failed)
                }
            }
            if let mgSession, onlySlot == nil || onlySlot == "mg" {
                group.addTask {
                    let r = await Self.homeAttempt(
                        { let x = await self.miguLikedSongs(session: mgSession)
                          return (x.songs, x.diagnostic) },
                        isFailed: { songs, diag in
                            songs.isEmpty && !diag.contains("成功") }
                    )
                    return HomeSlotResult(
                        id: .mgLiked, value: .songs(r.value),
                        diagnostic: "咪咕 " + r.diagnostic, failed: r.failed)
                }
            }
            for await result in group {
                results[result.id] = result
            }
        }

        var diagnostics: [String] = []
        var anyHole = false
        var qqLikedDiagIndex: Int?
        // v57：单槽模式下未被拉的槽走 carried 列（当前已发布
        // 内容原样），不产诊断、不算洞；被拉槽缺结果（无会话）
        // 在单槽模式下算洞，全量模式维持旧口径（占位行处理）。
        var qqLikedList: [Song] = []
        // v102：本轮 QQ 是否新鲜成功（打戳清理口径；单槽
        // 模式 carried 列恒 false）。
        var qqLikedFresh = false
        if onlySlot != nil, onlySlot != "qq" {
            qqLikedList = carried["qq"] ?? []
        } else if qqSession != nil, let r = results[.qqLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.qqLiked {
                qqLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                qqLikedList = songs
                if !r.failed { homeLastGood.qqLiked = songs }
                else { anyHole = true }
                qqLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            qqLikedDiagIndex = diagnostics.count - 1
        } else if onlySlot == "qq" {
            anyHole = true
        }
        var neLikedList: [Song] = []
        var neLikedDiagIndex: Int?
        // v102：本轮网易是否新鲜成功（打戳清理口径）。
        var neLikedFresh = false
        if onlySlot != nil, onlySlot != "ne" {
            neLikedList = (carried["ne"] ?? []) + cloudSongs
        } else if neteaseSession != nil, let r = results[.neLibrary],
           case .library(let liked, _) = r.value {
            var likedList = liked
            if r.failed, let good = homeLastGood.neLiked {
                likedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                if !r.failed { homeLastGood.neLiked = liked }
                else { anyHole = true }
                neLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            neLikedDiagIndex = diagnostics.count - 1
            neLikedList = likedList + cloudSongs
        } else if onlySlot == "ne" {
            anyHole = true
        }
        var kgLikedList: [Song] = []
        var kgLikedDiagIndex: Int?
        // v102：本轮酷狗是否新鲜成功（打戳清理口径）。
        var kgLikedFresh = false
        if onlySlot != nil, onlySlot != "kg" {
            kgLikedList = carried["kg"] ?? []
        } else if kugouSession != nil, let r = results[.kgLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.kgLiked {
                kgLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                kgLikedList = songs
                if !r.failed { homeLastGood.kgLiked = songs }
                else { anyHole = true }
                kgLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            kgLikedDiagIndex = diagnostics.count - 1
        } else if onlySlot == "kg" {
            anyHole = true
        }
        // v140：汽水列（单槽 carried / 全量拉取同酷狗口径）。
        var sqLikedList: [Song] = []
        var sqLikedDiagIndex: Int?
        var sqLikedFresh = false
        if onlySlot != nil, onlySlot != "sq" {
            sqLikedList = carried["sq"] ?? []
        } else if sodaSession != nil, let r = results[.sqLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.sqLiked {
                sqLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                sqLikedList = songs
                if !r.failed { homeLastGood.sqLiked = songs }
                else { anyHole = true }
                sqLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            sqLikedDiagIndex = diagnostics.count - 1
        } else if onlySlot == "sq" {
            anyHole = true
        }
        var kglLikedList: [Song] = []
        var kglLikedDiagIndex: Int?
        var kglLikedFresh = false
        if onlySlot != nil, onlySlot != "kgl" {
            kglLikedList = carried["kgl"] ?? []
        } else if kglSession != nil, let r = results[.kglLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.kglLiked {
                kglLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                kglLikedList = songs
                if !r.failed { homeLastGood.kglLiked = songs }
                else { anyHole = true }
                kglLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            kglLikedDiagIndex = diagnostics.count - 1
        } else if onlySlot == "kgl" {
            anyHole = true
        }
        var mgLikedList: [Song] = []
        var mgLikedDiagIndex: Int?
        var mgLikedFresh = false
        if onlySlot != nil, onlySlot != "mg" {
            mgLikedList = carried["mg"] ?? []
        } else if mgSession != nil, let r = results[.mgLiked],
           case .songs(let songs) = r.value {
            if r.failed, let good = homeLastGood.mgLiked {
                mgLikedList = good
                diagnostics.append(r.diagnostic + "（已保留上次数据）")
            } else {
                mgLikedList = songs
                if !r.failed { homeLastGood.mgLiked = songs }
                else { anyHole = true }
                mgLikedFresh = !r.failed
                diagnostics.append(r.diagnostic)
            }
            mgLikedDiagIndex = diagnostics.count - 1
        } else if onlySlot == "mg" {
            anyHole = true
        }

        var likedItems: [RecommendationItem] = []
        if qqSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .qq, area: "收藏歌曲"))
        }
        if neteaseSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .netease, area: "收藏歌曲"))
        }

        if kugouSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .kugou, area: "收藏歌曲"))
        }
        if sodaSession == nil {
            likedItems.append(Self.loginPlaceholder(source: .qishui, area: "收藏歌曲"))
        }
        // v102：首次见面打戳（口径同 homeFeed 组装路）——
        // 定稿后、合并前读戳/打戳，合并吃打戳副本。
        let firstSeen = Self.applyFirstSeenStamps(
            lists: [qqLikedList, neLikedList,
                    kgLikedList, sqLikedList,
                    kglLikedList, mgLikedList],
            fresh: [qqLikedFresh, neLikedFresh,
                    kgLikedFresh, sqLikedFresh,
                    kglLikedFresh, mgLikedFresh])
        let qqStampUsed = firstSeen.stampUsed.first ?? false
        let mergedLikedSongs = Self.mergeFavoritesByTime(
            firstSeen.lists
        )
        // v65（任务一追加①）：待定过滤发布（口径同
        // homeFeed 组装路）：待定删除滤掉、待定收藏并回。
        let likedSongs = Self.applyQQPendingFilter(
            to: mergedLikedSongs)
        likedItems += likedSongs.prefix(60).map {
            RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil)
        }
        // v63（任务二③）：QQ 写段前移，口径同 homeFeed 组
        // 装路（复查结论 → 重试结论 → 逐试参数账，排在本行
        // 一切追加段之首）。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.qqVerifyProbeSuffix()
            diagnostics[idx] += Self.qqWriteProbeSuffix()
            diagnostics[idx] += Self.qqWriteParamProbeSuffix()
        }
        // v65（任务一追加③）：待定计数在诊断行可见。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx),
           Self.qqPendingCount() > 0 {
            diagnostics[idx] += " 待定\(Self.qqPendingCount())"
        }
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            let inSection = likedSongs.filter { $0.source == .qq }.count
            diagnostics[idx] += "（分区 \(inSection) 首）"
        }
        // v58（任务二审计）：时间戳覆盖率同组装路口径（单槽
        // 模式下只有被拉槽有诊断行，carried 槽不追加）。
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(qqLikedList)
        }
        if let idx = neLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.neteaseTimeCoverage(neLikedList)
        }

        if let idx = kgLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(kgLikedList)
        }
        if let idx = sqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(sqLikedList)
        }
        if let idx = kglLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(kglLikedList)
        }
        if let idx = mgLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.favoriteTimeCoverage(mgLikedList)
        }
        // v60（任务四）：估时排序标记，口径同 homeFeed 组装路。
        // v102：QQ 行改打戳口径——本轮有条目按预存戳排序
        // 时拼「 打戳排序」并取代估时标记。
        let mergeLists = [qqLikedList, neLikedList,
                          kgLikedList, sqLikedList,
                          kglLikedList, mgLikedList]
        if let idx = qqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += qqStampUsed
                ? " 打戳排序"
                : Self.estimateSortMarker(
                    lists: mergeLists, index: 0)
        }
        if let idx = neLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 1)
        }

        if let idx = kgLikedDiagIndex, diagnostics.indices.contains(idx) {
            // v140：lists 现四列，酷狗下标 2（此前传 3
            // 越界恒空标记）；汽水下标 3。
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 2)
        }
        if let idx = sqLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 3)
        }
        if let idx = kglLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 4)
        }
        if let idx = mgLikedDiagIndex, diagnostics.indices.contains(idx) {
            diagnostics[idx] += Self.estimateSortMarker(
                lists: mergeLists, index: 5)
        }
        // （QQ 写段已前移到分区段之前，见上方 v63 注。）
        let section = RecommendationSection(
            title: "收藏歌曲", items: likedItems,
            allSongs: likedSongs.isEmpty ? nil : likedSongs
        )
        let anySession = qqSession != nil || neteaseSession != nil
            || kugouSession != nil || sodaSession != nil
            || kglSession != nil || mgSession != nil
        // v59：回带本程收敛对账——全量模式四槽都拉过、按会话
        // 入表；单槽模式只入被拉的那一槽。
        var statusSlots: [String] = []
        if let onlySlot {
            statusSlots = [onlySlot]
        } else {
            if qqSession != nil { statusSlots.append("qq") }
            if neteaseSession != nil { statusSlots.append("ne") }
            if kugouSession != nil { statusSlots.append("kg") }
            if sodaSession != nil { statusSlots.append("sq") }
            if kglSession != nil { statusSlots.append("kgl") }
            if mgSession != nil { statusSlots.append("mg") }
        }
        return (section, diagnostics, anySession && !anyHole,
                slotStatusSnapshot(since: fetchStart, slots: statusSlots))
    }

    /// v58（任务二审计）：「 时戳x/y」——该平台列表里带合法
    /// 收藏时间的条数 / 总数，拼在平台喜欢诊断行尾：合并排序
    /// 是否真按时间在跑、哪个平台没时间，下一张截图直接读。
    private static func favoriteTimeCoverage(_ list: [Song]) -> String {
        guard !list.isEmpty else { return "" }
        let timed = list.filter { ($0.favoriteTime ?? 0) > 0 }.count
        return " 时戳\(timed)/\(list.count)"
    }

    /// v59（任务五）：网易覆盖率拆开写——喜欢与云盘是两个时间
    /// 来源（喜欢靠歌单详情 trackIds.at 回填、云盘靠 addTime），
    /// 混成一个 x/979 读不出喜欢到底填上没有。拆分口径 =
    /// sourceLabel：云盘行带「网易云盘」标签、喜欢行无标签。
    private static func neteaseTimeCoverage(_ combined: [Song]) -> String {
        guard !combined.isEmpty else { return "" }
        let liked = combined.filter { $0.sourceLabel == nil }
        let cloud = combined.filter { $0.sourceLabel != nil }
        let likedTimed = liked.filter {
            ($0.favoriteTime ?? 0) > 0
        }.count
        let cloudTimed = cloud.filter {
            ($0.favoriteTime ?? 0) > 0
        }.count
        return " 时戳 喜欢\(likedTimed)/\(liked.count)"
            + " 云盘\(cloudTimed)/\(cloud.count)"
    }

    /// v28：三平台收藏按收藏时间交错合并（对标安卓 FavoriteTime 的
    /// 用法）：favoriteTime 降序（新收藏在前）。
    /// v35（ITEM H）曾定「无时间戳条目网易优先置顶」；v60（任务
    /// 四，用户 2026-11-30 13:04 取消该规矩）：全列表统一按收藏
    /// 时间排——有真实 favoriteTime 的按时间降序；无时间的按
    /// 「平台内名次估算时间」参与排序：各平台喜欢列表的服务端

    /// 的在前），取条目在本平台无时间子列中的名次分数
    /// f = i / (N − 1)（N = 1 时 f = 0），估算时间 = 本次合并
    /// 真实时间最大值 − f ×（最大值 − 最小值），即把每个平台
    /// 的无时间子列均匀铺满真实时间区间。本次合并完全没有真
    /// 实时间时无从估算，退回稳定拼接（保持输入平台列顺序、
    /// 无任何平台优先）。估算只是排序键、只活在本函数局部
    /// （(song, key) 元组、排完剥离），不写回 Song、不加字段。
    /// 近似性：跨平台相对位置是按名次比例推断的、非真实收藏
    /// 先后；同平台内的相对序与服务端一致。Swift sorted 稳
    /// 定，键相同保持输入原序。
    private static func mergeFavoritesByTime(_ lists: [[Song]]) -> [Song] {
        let realTimes = lists.flatMap { $0 }
            .compactMap { $0.favoriteTime }
            .filter { $0 > 0 }
        guard let maxReal = realTimes.max(),
              let minReal = realTimes.min() else {
            return lists.flatMap { $0 }
        }
        let range = Double(maxReal - minReal)
        let maxKey = Double(maxReal)
        // v94：键元组带 isReal——估时键在 fraction=0 时
        // 恰等于 maxKey（= 最大真实时间），与真时间条
        // 目同键时估时不得压过真时间（设备实证：刚收
        // 藏的酷狗歌被 QQ 首位估时顶到其下）。排序同
        // 键时真时间在前。
        var keyed: [(song: Song, key: Double, isReal: Bool)] = []
        for list in lists {
            let untimedCount = list.filter {
                ($0.favoriteTime ?? 0) <= 0
            }.count
            var untimedIndex = 0
            for song in list {
                let time = song.favoriteTime ?? 0
                if time > 0 {
                    keyed.append((song, Double(time), true))
                } else {
                    let fraction = untimedCount > 1
                        ? Double(untimedIndex) / Double(untimedCount - 1)
                        : 0
                    untimedIndex += 1
                    keyed.append(
                        (song, maxKey - fraction * range, false))
                }
            }
        }
        return keyed.sorted {
            if $0.key != $1.key { return $0.key > $1.key }
            return $0.isReal && !$1.isReal
        }.map { $0.song }
    }

    /// v60（任务四）：估时排序标记——本次合并有真实时间、且该
    /// 平台列表含无时间条目（其排序位置由名次估算得出）时，
    /// 该平台喜欢诊断行尾拼「 估时排序」；全真实时间或完全
    /// 无真实时间（退回稳定拼接）时不拼。
    private static func estimateSortMarker(
        lists: [[Song]], index: Int
    ) -> String {
        guard lists.indices.contains(index) else { return "" }
        let anyReal = lists.flatMap { $0 }.contains {
            ($0.favoriteTime ?? 0) > 0
        }
        guard anyReal else { return "" }
        let hasUntimed = lists[index].contains {
            ($0.favoriteTime ?? 0) <= 0
        }
        return hasUntimed ? " 估时排序" : ""
    }

    /// v102：首次见面打戳存储——UserDefaults 整表
    /// [键: 毫秒]，键口径见 firstSeenStampKey。跨同步持
    /// 久（UserDefaults 在重签重装后仍可读，口径同 v84
    /// 双写兜底的存活层）。整表读-改-写在锁内串行（两处
    /// 组装漏斗可能同会话内先后/并发调用）。
    private static let firstSeenStampsDefaultsKey =
        "favorites.firstSeen.v1"
    private static let firstSeenStampsLock = NSLock()

    /// v102：打戳键 = 平台前缀 + 歌曲稳定标识。QQ 用数
    /// 字 songId + songType 复合键（与收藏删除认歌口径
    /// 一致；解析层 v35 已回填 qqNumericId/qqSongType），
    /// 两字段缺失才兜底 songmid；其余平台用各自 id。
    private static func firstSeenStampKey(for song: Song) -> String {
        switch song.source {
        case .qq:
            if let numericId = song.qqNumericId,
               let songType = song.qqSongType {
                return "qq|\(numericId)|\(songType)"
            }
            return "qq|mid|\(song.id)"
        case .netease:
            return "ne|\(song.id)"
        case .kugou:
            return "kg|\(song.id)"
        case .qishui:
            return "sq|\(song.id)"
        case .kugouLite:
            return "kgl|\(song.id)"
        case .migu:
            return "mg|\(song.id)"
        }
    }

    /// v148：首次见面打戳（两处喜欢组装漏斗在六平台列
    /// 表定稿后、mergeFavoritesByTime 之前调用），全部
    /// 喜欢严格按收藏时间倒序的兜底时间源。真值表：
    /// - 有真实 favoriteTime → 原样参与排序，不读/不打戳。
    /// - 无真实时间 + 已有戳 → 戳作收藏时间本轮参与。
    /// - 无真实时间 + 无戳 + 该平台已建基线（此前同步过）
    ///   → 新收藏，戳 = now − 位次，本轮立即参与（刚收
    ///   藏的歌当轮就排到最前，不再等下一轮自愈）。
    /// - 无真实时间 + 无戳 + 该平台首建基线（首次同步，
    ///   如 v148 前汽水/咪咕靠伪时间、从未打戳）→ 戳按
    ///   名次铺进本轮真实时间区间（无真实时间则 now−位次）
    ///   并本轮参与：整列不假装全是刚收藏压顶，相对序
    ///   与服务端列表一致，之后新收藏走上一行。
    /// - fresh 且定稿非空 → 清该平台已不在列的戳（取消
    ///   收藏清戳、再收藏得新戳）；失败/回退轮不清。
    /// 基线标记持久化；已有戳的平台视为基线已建（升级
    /// 兼容）。返回（喂合并的副本列，各平台是否用了戳）。
    /// 原列表不改（诊断 时戳x/y 只数真实时间）。
    private static let firstSeenBaselineDefaultsKey =
        "favorites.firstSeen.baseline.v1"

    private static func applyFirstSeenStamps(
        lists: [[Song]], fresh: [Bool]
    ) -> (lists: [[Song]], stampUsed: [Bool]) {
        let nowMs = Date().timeIntervalSince1970 * 1000
        firstSeenStampsLock.lock()
        defer { firstSeenStampsLock.unlock() }
        var stamps = UserDefaults.standard.dictionary(
            forKey: firstSeenStampsDefaultsKey)
            as? [String: Double] ?? [:]
        var baselines = Set(UserDefaults.standard.stringArray(
            forKey: firstSeenBaselineDefaultsKey) ?? [])
        var changed = false
        var baselineChanged = false
        let realTimes = lists.flatMap { $0 }
            .compactMap { $0.favoriteTime }.filter { $0 > 0 }
        let maxReal = realTimes.max().map(Double.init)
        let minReal = realTimes.min().map(Double.init)
        var outLists: [[Song]] = []
        var stampUsed: [Bool] = []
        for (index, list) in lists.enumerated() {
            var stamped = list
            var used = false
            let prefix = list.first.map {
                String(firstSeenStampKey(for: $0)
                    .split(separator: "|").first ?? "")
            } ?? ""
            let hasBaseline = prefix.isEmpty
                || baselines.contains(prefix)
                || stamps.keys.contains { $0.hasPrefix(prefix + "|") }
            let untimedCount = list.filter {
                ($0.favoriteTime ?? 0) <= 0
            }.count
            var untimedIndex = 0
            for i in stamped.indices
            where (stamped[i].favoriteTime ?? 0) <= 0 {
                let key = firstSeenStampKey(for: stamped[i])
                if let stamp = stamps[key], stamp > 0 {
                    stamped[i].favoriteTime = Int64(stamp)
                    used = true
                } else {
                    let stamp: Double
                    if hasBaseline {
                        stamp = nowMs - Double(untimedIndex)
                    } else if let maxReal, let minReal {
                        let fraction = untimedCount > 1
                            ? Double(untimedIndex)
                                / Double(untimedCount - 1)
                            : 0
                        stamp = maxReal
                            - fraction * (maxReal - minReal)
                    } else {
                        stamp = nowMs - Double(untimedIndex)
                    }
                    stamps[key] = stamp
                    changed = true
                    stamped[i].favoriteTime = Int64(stamp)
                    used = true
                }
                untimedIndex += 1
            }
            if !prefix.isEmpty, !list.isEmpty,
               index < fresh.count, fresh[index],
               !baselines.contains(prefix) {
                baselines.insert(prefix)
                baselineChanged = true
            }
            if index < fresh.count, fresh[index], !list.isEmpty,
               !prefix.isEmpty {
                let live = Set(
                    list.map { firstSeenStampKey(for: $0) })
                for key in Array(stamps.keys)
                where key.hasPrefix(prefix + "|")
                    && !live.contains(key) {
                    stamps.removeValue(forKey: key)
                    changed = true
                }
            }
            outLists.append(stamped)
            stampUsed.append(used)
        }
        if changed {
            UserDefaults.standard.set(
                stamps, forKey: firstSeenStampsDefaultsKey)
        }
        if baselineChanged {
            UserDefaults.standard.set(
                Array(baselines),
                forKey: firstSeenBaselineDefaultsKey)
        }
        return (outLists, stampUsed)
    }

    /// v148：App 内乐观收藏/取消的打戳口径——收藏当下
    /// 戳 = now 落盘，同步回来即使服务端没给收藏时间，
    /// 也按收藏时刻排最前、不被刷新打乱；取消即清戳，
    /// 再收藏得新戳。RecommendationsService 补丁路调用。
    static func recordOptimisticFavorite(
        _ song: Song, collected: Bool
    ) {
        firstSeenStampsLock.lock()
        defer { firstSeenStampsLock.unlock() }
        var stamps = UserDefaults.standard.dictionary(
            forKey: firstSeenStampsDefaultsKey)
            as? [String: Double] ?? [:]
        let key = firstSeenStampKey(for: song)
        if collected {
            stamps[key] = Date().timeIntervalSince1970 * 1000
        } else {
            stamps.removeValue(forKey: key)
        }
        UserDefaults.standard.set(
            stamps, forKey: firstSeenStampsDefaultsKey)
    }

    /// v56：四槽收藏指纹——四槽并发各发一次便宜调用，与
    /// likedOnlyFeed 同绑 v46/v47 TaskLocal（绕本地缓存 +
    /// _juhe_ts 破服务端边缘缓存），否则指纹会被旧响应钉住、
    /// 变化永远探不到。单槽失败只缺该槽，不拖垮整轮。
    func favoritesFingerprints(
        qqSession: MusicSession?, neteaseSession: MusicSession?,
        kugouSession: MusicSession?
    ) async -> [String: String] {
        var result: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            if let qqSession {
                group.addTask {
                    let fp = await Self.$bypassResponseCache
                        .withValue(true) {
                            await Self.$bustServerCache
                                .withValue(true) {
                                    await self.qqFingerprint(
                                        session: qqSession)
                                }
                        }
                    return ("qq", fp)
                }
            }
            if let neteaseSession {
                group.addTask {
                    let fp = await Self.$bypassResponseCache
                        .withValue(true) {
                            await Self.$bustServerCache
                                .withValue(true) {
                                    await self.neteaseFingerprint(
                                        session: neteaseSession)
                                }
                        }
                    return ("ne", fp)
                }
            }

            if let kugouSession {
                group.addTask {
                    let fp = await Self.$bypassResponseCache
                        .withValue(true) {
                            await Self.$bustServerCache
                                .withValue(true) {
                                    await KugouClient.shared
                                        .likedFingerprint(
                                            session: kugouSession)
                                }
                        }
                    return ("kg", fp)
                }
            }
            // v140：汽水指纹槽（会话内部取；SodaClient
            // 内 30 秒节流，快轮询不打爆接口）。
            if let sodaSession = SessionStore.shared
                .session(for: .qishui) {
                group.addTask {
                    let fp = await SodaClient.shared
                        .likedFingerprint(session: sodaSession)
                    return ("sq", fp)
                }
            }
            if let kglSession = SessionStore.shared
                .session(for: .kugouLite) {
                group.addTask {
                    let fp = await KugouLiteClient.shared
                        .likedFingerprint(session: kglSession)
                    return ("kgl", fp)
                }
            }
            if let mgSession = SessionStore.shared
                .session(for: .migu) {
                group.addTask {
                    let fp = await MiguClient.shared
                        .likedFingerprint(session: mgSession)
                    return ("mg", fp)
                }
            }
            for await (slot, fp) in group {
                if let fp { result[slot] = fp }
            }
        }
        return result
    }

    /// v56：QQ 指纹——网页口只拉第一窗（sin=0、ein=100，
    /// reqtype 1 优先、0 兜底，与全量路的档位实证一致）：
    /// 指纹 = 服务端总数 + 前 20 条条目 ID 序。新收藏/取消
    /// 必落在头部或总数上，一窗足够判变；全量拉取仍走
    /// qqLikedSongs 原路，本方法不产出歌曲。
    private func qqFingerprint(
        session: MusicSession
    ) async -> String? {
        for reqtype in [1, 0] {
            guard let request = try? SourceEndpoints
                    .qqFavAssetRequest(
                        reqtype: reqtype, sin: 0, ein: 100,
                        session: session),
                  let data = try? await perform(request),
                  let raw = try? JSONSerialization.jsonObject(
                      with: data),
                  let json = raw as? [String: Any],
                  (json["code"] as? Int) == 0,
                  let payload = json["data"] as? [String: Any],
                  let entries = Self.qqAssetEntries(in: payload),
                  !entries.isEmpty
            else { continue }
            let total = (payload["totalsong"] as? Int)
                ?? (payload["total"] as? Int)
                ?? (payload["totalsongnum"] as? Int)
                ?? (payload["songnum"] as? Int)
            let head = entries.prefix(20).map { entry -> String in
                let (mid, numeric) = Self.qqAssetEntryID(entry)
                return mid ?? numeric
                    ?? Self.qqAssetParse(entry)?.id ?? ""
            }
            return "t\(total ?? -1)|"
                + head.joined(separator: ",")
        }
        return nil
    }

    /// v56：网易指纹——用户歌单列表一次调用（与全量路同一
    /// neteaseUserPlaylists），取首张（我喜欢，与 neteaseLibrary
    /// 同口径）的 trackCount + updateTime。列表接口本身即
    /// 强一致读数（v53 设备实证歌单回退路更新正常），计数或
    /// 更新时间任一变即判变。
    private func neteaseFingerprint(
        session: MusicSession
    ) async -> String? {
        let (playlists, _) = await neteaseUserPlaylists(
            session: session)
        guard let first = playlists?.first else { return nil }
        let count = (first["trackCount"] as? Int) ?? -1
        let updated = (first["updateTime"] as? Int) ?? 0
        return "c\(count)|u\(updated)"
    }

    /// KugouClient 喜欢单全量（认领 + 分页拉全 + addtime 真
    /// 时间），LikedSlotStatus 落 "kg"，authority = 服务端
    /// 总数（get_list_all_file 的 count，与 QQ/网易同走权威
    /// 对账收敛）；诊断带认领结果（单名 + 单 id + 该单自报
    /// 总数——认领错单是设计点名风险，截图可核）与粘性写
    /// 探针。半登录（会话在、无 token）：不发请求、如实报
    /// 「收藏同步需完整登录」，不写成功状态、不假成功。
    /// v134：酷狗每日推荐包装（诊断口径同网易/QQ）。
    private func kugouDailySongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        do {
            let songs = try await KugouClient.shared
                .dailyRecommendSongs(session: session)
            return (songs, songs.isEmpty
                ? "每日推荐失败：接口回空"
                : "每日推荐成功：\(songs.count) 首")
        } catch {
            return ([], "每日推荐失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    /// v134：酷狗推荐歌单包装。
    private func kugouRecommendedPlaylists(
        session: MusicSession
    ) async -> (items: [RecommendationItem], diagnostic: String) {
        do {
            let playlists = try await KugouClient.shared
                .recommendedPlaylists(session: session)
            let items = playlists.map { entry in
                RecommendationItem(
                    title: entry.title, subtitle: entry.subtitle,
                    song: nil, keyword: nil,
                    playlist: PlaylistRef(
                        source: .kugou, id: entry.id,
                        title: entry.title))
            }
            return (items, items.isEmpty
                ? "推荐歌单失败：接口回空"
                : "推荐歌单成功：\(items.count) 个")
        } catch {
            return ([], "推荐歌单失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    private func kugouLikedSongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        let uncollectProbe = KugouClient.shared.lastUncollectProbe
        let uncollectSuffix = uncollectProbe.isEmpty
            ? "" : "；\(uncollectProbe)"
        let auth = KugouClient.auth(for: session)
        guard auth.playbackReady else {
            // v128 根因落点：此前守卫不过直接回 0 首、
            // 不写任何探针，v126 续期与 v127 探针全被
            // 挡在这道门外（同步跑完设置页仍「暂无
            // 记录」）。现在跳过必写探针并带凭证形状，
            // 且文案明示重新登录、不静默装 0 首。
            KugouClient.shared.noteSyncSlotProbe(
                "skip notready "
                    + KugouClient.authShape(session: session))
            return ([], "我喜欢失败：酷狗登录已过期，"
                + "请重新登录酷狗音乐（缺完整凭证）"
                + uncollectSuffix)
        }
        do {
            let result = try await KugouClient.shared.likedSongs(
                session: session)
            lastLikedSlotStatus["kg"] = LikedSlotStatus(
                fetched: result.songs.count, authority: result.total,
                idHash: Self.idSetHash(result.songs), at: Date()
            )
            let probe = KugouClient.shared.lastCollectionProbe
            // v90：首条条目形状探针（键名 + 时间类键原值，
            // 定因 addtime 映射 0/10；纯诊断拼接）。
            let entryProbe = KugouClient.shared.lastLikedEntryProbe
            return (result.songs, "我喜欢成功：\(result.songs.count) 首"
                + "（认领「\(result.claim.name)」#\(result.claim.listId)"
                + " 单报总数\(result.claim.total) 拉到总数\(result.total)"
                + (probe.isEmpty ? "" : " \(probe)")
                + (entryProbe.isEmpty ? "" : " \(entryProbe)")
                + "）"
                + uncollectSuffix
                + (Self.bypassResponseCache ? " 绕缓存✓" : ""))
        } catch {
            let probe = KugouClient.shared.lastCollectionProbe
            return ([], "我喜欢失败："
                + String(error.localizedDescription.prefix(60))
                + (probe.isEmpty ? "" : "（\(probe)）")
                + uncollectSuffix)
        }
    }

    /// v140：汽水每日推荐包装（诊断口径同酷狗）。
    private func sodaDailySongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        do {
            let songs = try await SodaClient.shared
                .dailySongs(session: session)
            return (songs, songs.isEmpty
                ? "每日推荐失败：接口回空"
                : "每日推荐成功：\(songs.count) 首")
        } catch {
            return ([], "每日推荐失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    /// v140：汽水推荐歌单包装。
    private func sodaRecommendedPlaylists(
        session: MusicSession
    ) async -> (items: [RecommendationItem], diagnostic: String) {
        do {
            let playlists = try await SodaClient.shared
                .recommendedPlaylists(session: session)
            let items = playlists.map { entry in
                RecommendationItem(
                    title: entry.title, subtitle: entry.subtitle,
                    song: nil, keyword: nil,
                    playlist: PlaylistRef(
                        source: .qishui, id: entry.id,
                        title: entry.title))
            }
            return (items, items.isEmpty
                ? "推荐歌单失败：接口回空"
                : "推荐歌单成功：\(items.count) 个")
        } catch {
            return ([], "推荐歌单失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    /// v140：汽水我喜欢包装——LikedSlotStatus 落 "sq"，
    /// authority = 拉到总数（汽水无服务端总数口径，
    /// 与列表同源对账）。
    private func sodaLikedSongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        do {
            let result = try await SodaClient.shared.likedSongs(
                session: session)
            lastLikedSlotStatus["sq"] = LikedSlotStatus(
                fetched: result.songs.count, authority: result.total,
                idHash: Self.idSetHash(result.songs), at: Date()
            )
            return (result.songs,
                "我喜欢成功：\(result.songs.count) 首"
                + "（认领「\(result.claimName)」"
                + " 拉到总数\(result.total)）"
                + (Self.bypassResponseCache ? " 绕缓存✓" : ""))
        } catch {
            return ([], "我喜欢失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    /// v147：概念版我喜欢包装（口径同 sodaLikedSongs）。
    private func kugouLiteLikedSongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        do {
            let result = try await KugouLiteClient.shared
                .likedSongs(session: session)
            lastLikedSlotStatus["kgl"] = LikedSlotStatus(
                fetched: result.songs.count, authority: result.total,
                idHash: Self.idSetHash(result.songs), at: Date()
            )
            return (result.songs,
                "我喜欢成功：\(result.songs.count) 首"
                + "（认领「\(result.claimName)」"
                + " 拉到总数\(result.total)）")
        } catch {
            return ([], "我喜欢失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    /// v147：咪咕我喜欢包装。
    private func miguLikedSongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        do {
            let result = try await MiguClient.shared
                .likedSongs(session: session)
            lastLikedSlotStatus["mg"] = LikedSlotStatus(
                fetched: result.songs.count, authority: result.total,
                idHash: Self.idSetHash(result.songs), at: Date()
            )
            return (result.songs,
                "我喜欢成功：\(result.songs.count) 首"
                + "（认领「\(result.claimName)」"
                + " 拉到总数\(result.total)）")
        } catch {
            return ([], "我喜欢失败："
                + String(error.localizedDescription.prefix(60)))
        }
    }

    // MARK: - 收藏真写（v35 ITEM I）与网易云盘（v35 ITEM J/K）

    /// 收藏 / 取消收藏：三平台逐个按安卓实证形状真发写请求、按
    /// 回执判成败——网易 EAPI /api/song/like {trackId, userid,
    /// like}（code==200 为成）；QQ musicu PlaylistDetailWrite 的
    /// AddSonglist/DelSonglist（dirId=201 我喜欢歌单，v_songInfo
    /// [{songId 数字, songType}]；v62 起 QQ 写走安卓写路传输、
    /// 判据改写后复查状态翻转，回包码只作进复查的门票；v64 起
    /// Del 歌单路两试未变再走 SongFavWrite/CancelFavSong 兜底）；

    /// 判错即成败）。任一失败抛 SourceError 带真实原因，调用方
    /// （播放页爱心）据此回滚乐观状态并提示。
    /// v65（任务一）：QQ 写门闩（本体见 setFavoriteBody；

    /// - 同歌同目标在途 → 合并，直接返回不再发写（连点
    ///   不再叠 -1/2001 噪音请求）；
    /// - 同歌异目标在途 → 等前一笔的完成票落定再重判；
    /// - 待定删除中重复取消 → 合并返回；待定删除中点成
    ///   收藏（反悔）→ 摘待定、照常走 Add。
    /// - 待定收藏同理对称：重复收藏合并、改口取消摘待定
    ///   走 Del。
    func setFavorite(song: Song, collected: Bool) async throws {
        guard song.source == .qq else {
            try await setFavoriteBody(song: song, collected: collected)
            return
        }
        let key = Self.qqWriteKey(song)
        var myTurn: QQWriteTurn?
        // 领票（须在 qqWriteGateLock 内调用）：登记本笔为
        // 该歌的在途写，收尾时凭票号摘除（见下方收尾段）。
        func claimTurn(_ target: Bool) {
            let turn = QQWriteTurn()
            Self.qqInFlightWrites[key] = (target: target, turn: turn)
            myTurn = turn
        }
        while myTurn == nil {
            var waitTurn: QQWriteTurn?
            var merged = false
            Self.qqWriteGateLock.lock()
            if collected, Self.qqPendingAdds[key] != nil {
                // 待定收藏中又点收藏 → 合并（已在确认路上）。
                merged = true
            } else if !collected, Self.qqPendingDeletes[key] != nil {
                // 待定删除中又点取消 → 合并。
                merged = true
            } else if collected, Self.qqPendingDeletes[key] != nil {
                // 待定删除中反悔重收藏 → 摘待定、走 Add。
                Self.qqPendingDeletes[key] = nil
                claimTurn(true)
            } else if !collected, Self.qqPendingAdds[key] != nil {
                // 待定收藏中改口取消 → 摘待定、走 Del。
                Self.qqPendingAdds[key] = nil
                claimTurn(false)
            } else if let inFlight = Self.qqInFlightWrites[key] {
                if inFlight.target == collected {
                    merged = true
                } else {
                    waitTurn = inFlight.turn
                }
            } else {
                claimTurn(collected)
            }
            Self.qqWriteGateLock.unlock()
            if merged { return }
            if let waitTurn { await waitTurn.wait() }
        }
        guard let turn = myTurn else { return }
        do {
            try await setFavoriteBody(song: song, collected: collected)
        } catch {
            Self.qqWriteGateLock.lock()
            if Self.qqInFlightWrites[key]?.turn === turn {
                Self.qqInFlightWrites[key] = nil
            }
            Self.qqWriteGateLock.unlock()
            turn.finish()
            throw error
        }
        Self.qqWriteGateLock.lock()
        if Self.qqInFlightWrites[key]?.turn === turn {
            Self.qqInFlightWrites[key] = nil
        }
        Self.qqWriteGateLock.unlock()
        turn.finish()
    }

    private func setFavoriteBody(
        song: Song, collected: Bool
    ) async throws {
        switch song.source {
        case .netease:
            guard let session = SessionStore.shared.session(for: .netease),
                  SessionStore.shared.isLoggedIn(.netease) else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.favorite", code: -3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "未登录\(song.source.displayName)，请先在设置页登录"]
                ))
            }
            guard let trackId = Int(song.id) else {
                throw SourceError.invalidResponse
            }
            let likeJSON = await neteaseEAPIJSON(
                apiPath: "/api/song/like",
                payload: [
                    "trackId": trackId,
                    "userid": Int(session.accountID) ?? 0,
                    "like": collected,
                ],
                session: session
            )
            guard let likeJSON, (likeJSON["code"] as? Int) == 200 else {
                let code = (likeJSON?["code"] as? Int).map { "（code \($0)）" }
                    ?? "（\(lastNeteaseEAPIProblem ?? "无响应")）"
                throw SourceError.network(NSError(
                    domain: "JuheMusic.neteaseLike", code: -1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "网易云\(collected ? "收藏" : "取消收藏")未成功\(code)"]
                ))
            }
        case .qq:
            guard let session = SessionStore.shared.session(for: .qq),
                  SessionStore.shared.isLoggedIn(.qq) else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.favorite", code: -3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "未登录\(song.source.displayName)，请先在设置页登录"]
                ))
            }
            guard let numericId = song.qqNumericId else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.qqLike", code: -2,
                    userInfo: [NSLocalizedDescriptionKey:
                        "这首 QQ 歌曲缺少数字 id，刷新列表后重试"]
                ))
            }
            // v62（任务二）：判据学安卓 changeSongLike——写回
            // 包码不可信（v61 实证 Del 回 code=0 却服务端不
            // 删）：写前先查当前状态、已达目标态直接成功不发
            // 写；发写后以「复查状态翻转」为最终判据（见
            // qqVerifyFavoriteOutcome）。写传输走 v62 任务一的
            // 安卓写路（qqAndroidWriteCall），读路不动。历史：
            // v40/v60 的「首试 + 刷新会话重试一次」保留在下方
            // 「回包不可接受」分支（同参数不因复查未变而重
            // 发；v63 起 Del 复查未变另有换 type 一发，参数
            // 已变、不算同发空转，见下方换 type 段）。
            // v63（任务二②）：写参按 type 值现构——首试用歌
            // 的存值（nil 按 0），Del 复查未变时换另一个 type
            // 值再发一次（见下方换 type 段），两发共用同一构
            // 造，差异只有 songType 本身。v64（任务一）：两发
            // 仍未变再走第三级 SongFavWrite/CancelFavSong 兜
            // 底（见复查段前的 songFavDeleteFallback）。
            let storedType = song.qqSongType ?? 0
            func makeWriteParam(_ typeValue: Int) -> [String: Any] {
                [
                    "dirId": 201,
                    "v_songInfo": [[
                        "songId": numericId,
                        "songType": typeValue,
                    ]],
                ]
            }
            let writeParam = makeWriteParam(storedType)
            let writeMethod = collected ? "AddSonglist" : "DelSonglist"
            let writeOpText = collected ? "收" : "删"
            let writeTitleText = String(song.title.prefix(6))
            let writeTypeText = song.qqSongType.map(String.init)
                ?? "空"
            // 写前状态：iOS 无单曲状态读接口，用绕缓存现拉
            // 的 DissInfo 成员判定兜底（qqFavoriteMembership）；
            // 查不到（nil）不拦写、照常发。
            if let membership = await qqFavoriteMembership(
                session: session, song: song
            ), membership == collected {
                Self.recordQQWriteParamProbe(
                    "QQ写参 \(writeOpText) \(writeTitleText)"
                    + " id=\(numericId) type=\(writeTypeText)"
                    + " 试0 code=已达目标态")
                return
            }
            // v61（任务二 b）逐试参数账沿用，v62 起格式带操作
            // 与标题（「QQ写参 <收|删> <标题> id type 试
            // code」），防同屏多次写操作互相歧义；type 记原
            // 值（nil 记「空」，与写参里的 ?? 0 区分）。
            // v63（任务二①）：每试再记回包摘要——回包 data 的
            // 顶层键清单 + retCode/code/subCode/msg/message
            // 等关键键的原值（整段 ≤160 字）；data 拿不到
            // （非 JSON / 缺 req_0 / 传输层失败）记「无回
            // 包」。回包码会撒谎（v61/v62 实证 code=0 不
            // 删），回包里还有什么字段、下次判读就靠这段。
            func writeResponseSummary(
                _ data: [String: Any]?
            ) -> String {
                guard let data else { return "无回包" }
                var parts: [String] = []
                let keys = data.keys.sorted()
                parts.append(
                    "键[" + keys.prefix(10)
                        .joined(separator: ",") + "]")
                for key in ["retCode", "code", "subCode",
                            "subcode", "msg", "message",
                            "retMsg", "errMsg"] {
                    guard let value = data[key] else { continue }
                    let text = (value as? String)
                        ?? (value as? NSNumber)?.stringValue
                        ?? "\(value)"
                    parts.append(
                        "\(key)=\(String(text.prefix(30)))")
                }
                return String(
                    parts.joined(separator: " ").prefix(160))
            }
            // v63（任务二②）：试次改自增计数——首试 1、回包
            // 不可接受的刷新重试 2、Del 换 type 再试顺延，
            // 账上顺序即实际发写顺序。
            // v64（任务一）：writeAttempt 泛化——module /
            // method 可换（默认歌单路 PlaylistDetailWrite +
            // writeMethod），每试必带「路=」标：歌单存值 /
            // 歌单换type<值> / SongFav① / SongFav②，截图按
            // 路逐级判读哪级回包说了什么、哪级把状态翻了。
            var writeAttemptCount = 0
            func writeAttempt(
                _ session: MusicSession, param: [String: Any],
                typeText: String, route: String,
                module: String =
                    "music.musicasset.PlaylistDetailWrite",
                method: String? = nil
            ) async -> (data: [String: Any]?, failure: String?) {
                writeAttemptCount += 1
                let outcome = await qqAndroidWriteCall(
                    module: module,
                    method: method ?? writeMethod, param: param,
                    session: session
                )
                let attemptCode = (outcome.data?["retCode"] as? Int)
                    ?? (outcome.data?["code"] as? Int)
                    ?? Self.qqCodeFromFailure(outcome.failure)
                Self.recordQQWriteParamProbe(
                    "QQ写参 \(writeOpText) \(writeTitleText)"
                    + " id=\(numericId) type=\(typeText)"
                    + " 路=\(route)"
                    + " 试\(writeAttemptCount)"
                    + " code=\(attemptCode ?? -1)"
                    + " \(writeResponseSummary(outcome.data))")
                return outcome
            }
            // 回包可接受口径（安卓同）：拿到 data 且模块码
            // ∈ {nil, 0, 80092}。这只是「进复查」的门票、不
            // 是成功判据（v61 实证回包 0 也会撒谎）。
            func writeAccepted(
                _ result: (data: [String: Any]?, failure: String?)
            ) -> Bool {
                guard let data = result.data else { return false }
                let code = (data["retCode"] as? Int)
                    ?? (data["code"] as? Int)
                return code == nil || code == 0 || code == 80092
            }
            // v63（任务二②）：被服务端接受的那一发所用的会
            // 话留存——Del 换 type 再试沿用同一会话，不另起
            // 凭证状态。
            var acceptedSession = session
            // v65（任务一追加②）：落库用时从首发写起算。
            let writeStartedAt = Date()
            var result = await writeAttempt(
                session, param: writeParam, typeText: writeTypeText,
                route: "歌单存值")
            if !writeAccepted(result) {
                // v60（任务一）：v59 设备实证 v40 重试仍不够——
                // 用户在聚合内取消 QQ 收藏第一次必败（服务端
                // code=2001）、手点第二次才成。v40 只重读
                // SessionStore 快照：快照没变时两次请求的凭证
                // 逐字相同、且几乎零间隔，等于把同一发重打。
                // 本轮把「用户手点的第二次」做实：先刷新凭证
                // 要素（refreshedQQSession：最新快照 + 合并
                // API 会话 Cookie 罐里本程轮换过的 Cookie，
                // authst/g_tk 都由 credential 现算随之更新），
                // 再静置约 0.8 秒（对齐手点第二次已隔数秒的
                // 成功条件）重发恰一次。重试回包可接受即出本
                // 分支、进下方写后复查定成败（v62 任务二，此
                // 前是直接按成功走）；仍不可接受才走下方抛
                // 错、文案带最终 code。幂等口径：首试若
                // 其实已在服务端生效，重试的 Add/Del 是对已
                // 达目标状态的重复提交、按服务端回包判成败，
                // 结论由写探针记录（QQ写 重试后成/重试仍败）。
                let refreshed = Self.refreshedQQSession(from: session)
                try? await Task.sleep(nanoseconds: 800_000_000)
                result = await writeAttempt(
                    refreshed, param: writeParam,
                    typeText: writeTypeText, route: "歌单存值")
                if writeAccepted(result) {
                    acceptedSession = refreshed
                    Self.recordQQWriteProbe("QQ写 重试后成")
                } else {
                    let finalCode = (result.data?["retCode"] as? Int)
                        ?? (result.data?["code"] as? Int)
                        ?? Self.qqCodeFromFailure(result.failure)
                    Self.recordQQWriteProbe(
                        "QQ写 重试仍败 code=\(finalCode ?? -1)")
                }
            }
            guard writeAccepted(result) else {
                let retCode = (result.data?["retCode"] as? Int)
                    ?? (result.data?["code"] as? Int)
                    ?? Self.qqCodeFromFailure(result.failure)
                throw SourceError.network(NSError(
                    domain: "JuheMusic.qqLike", code: retCode ?? -1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "QQ音乐\(collected ? "收藏" : "取消收藏")未成功："
                        + (result.failure
                            ?? "服务端 retCode=\(retCode ?? -1)")]
                ))
            }
            // v65（任务一追加②）：Add 写被接受即登记待定收
            // 藏——快拍复查确认后摘除（见复查段）；三拍未中
            // 保持登记、保持在列，交慢收敛确认或超时收尾。
            if collected {
                Self.registerQQPendingAdd(song: song)
            }
            // v64（任务一）：Del 第三级兜底（仅取消收藏用，
            // 下方 .unchanged 分支在歌单路两试尽后调用）——
            // 改走收藏库自己的写模块 music.musicasset
            // .SongFavWrite / CancelFavSong：安卓客户端只有
            // SongFavRead 读状态、没有这条写路，但专辑侧有
            // 平行的 AlbumFavWrite/CancelFavAlbum（外查实
            // 证），且「我喜欢」是收藏库视图、Add 能穿透而
            // 歌单 Del 不落库，Del 须落到收藏库本体才有戏。
            // 参数候选依次两形、每形恰一次：① v_songInfo
            // [{songId, songType=存值}]；② 仅当①回包属模块
            // / 方法 / 参数类错误（未过 writeAccepted 口径
            // ——模块码非 0 且不在可接受集、或无回包）才试
            // v_songId [songId]。每形被接受后静置 1.2s 复
            // 查：翻转记「SongFav<形>后成」成；未知按防误伤
            // 口径信回包成；确定未变即本级败（①被接受但未
            // 变不续②——②只治参数形错误，不治已接受的
            // 写）。写传输沿用 v62 安卓写路与被接受那发的
            // 会话。
            func songFavDeleteFallback() async -> Bool {
                let form1: [String: Any] = [
                    "v_songInfo": [[
                        "songId": numericId,
                        "songType": storedType,
                    ]],
                ]
                let first = await writeAttempt(
                    acceptedSession, param: form1,
                    typeText: String(storedType), route: "SongFav①",
                    module: "music.musicasset.SongFavWrite",
                    method: "CancelFavSong"
                )
                if writeAccepted(first) {
                    let outcome = (await qqVerifyFavoriteOutcome(
                        session: session, song: song,
                        target: collected,
                        delays: [1_200_000_000]
                    )).outcome
                    if outcome == .flipped {
                        Self.recordQQVerifyConclusion("SongFav①后成")
                        return true
                    }
                    if outcome == .unknown {
                        Self.recordQQVerifyConclusion("写后复查 未知")
                        return true
                    }
                    return false
                }
                let form2: [String: Any] = ["v_songId": [numericId]]
                let second = await writeAttempt(
                    acceptedSession, param: form2,
                    typeText: "无", route: "SongFav②",
                    module: "music.musicasset.SongFavWrite",
                    method: "CancelFavSong"
                )
                guard writeAccepted(second) else { return false }
                let outcome2 = (await qqVerifyFavoriteOutcome(
                    session: session, song: song,
                    target: collected,
                    delays: [1_200_000_000]
                )).outcome
                if outcome2 == .flipped {
                    Self.recordQQVerifyConclusion("SongFav②后成")
                    return true
                }
                if outcome2 == .unknown {
                    Self.recordQQVerifyConclusion("写后复查 未知")
                    return true
                }
                return false
            }
            // v62（任务二）：回包可接受 ≠ 成功——静置后复查
            // 状态，翻转到目标态才算成；两次复查都没翻转判
            // 失败（调用方乐观回滚 + 失败提示照旧）。
            // v63（任务二②）：Del 首试（存 type 值）复查确定
            // 未变时，自动换另一个 type 值再 Del 恰一次并复
            // 查一次——v61/v62 两轮实证：存值 type=1 的歌
            // Del 回 code=0 却不删，而收藏记录是 QQ 官方客
            // 户端建的、其 (songId, songType) 配对里的 type
            // 未必等于网页口 songtype；换值候选：存值 ≠0 试
            // 0、存值 ==0（或缺失按 0 发出）试 1。换 type 只
            // 限 Del、只此一次、仍须复查翻转才判成（回包码
            // 照旧不作数）；Add 路不做（收藏无既有记录要配
            // 对，v60 起实证可成）。
            // v65（任务一追加②）：写后复查改快节律三拍
            // （累计 ≈0.6s / 1.2s / 2s）——增减动作的确认
            // 压进 2 秒内，翻转记「落库用时≈Xs」（自首发
            // 写起算）。iOS 无 SongFavRead 式单曲状态读
            // （v62 定版），三拍仍走绕缓存 DissInfo 现拉
            // 判成员；三拍未中 Del 转待定删除、Add 转待
            // 定收藏，慢收敛兜底（见对账循环）。
            let verify = await qqVerifyFavoriteOutcome(
                session: session, song: song, target: collected,
                delays: [600_000_000, 600_000_000, 800_000_000],
                startedAt: writeStartedAt
            )
            switch verify.outcome {
            case .flipped:
                if collected {
                    Self.unregisterQQPendingAdd(song: song)
                }
                Self.recordQQVerifyConclusion(
                    "写后复查 已变 落库用时"
                    + Self.qqElapsedText(verify.elapsed))
            case .unknown:
                if collected {
                    Self.unregisterQQPendingAdd(song: song)
                }
                Self.recordQQVerifyConclusion("写后复查 未知")
            case .unchanged:
                var resolvedBySwap = false
                if !collected {
                    let altType = storedType != 0 ? 0 : 1
                    let swapResult = await writeAttempt(
                        acceptedSession,
                        param: makeWriteParam(altType),
                        typeText: String(altType),
                        route: "歌单换type\(altType)"
                    )
                    if writeAccepted(swapResult) {
                        let swapOutcome = (await qqVerifyFavoriteOutcome(
                            session: session, song: song,
                            target: collected,
                            delays: [1_200_000_000]
                        )).outcome
                        if swapOutcome == .flipped {
                            Self.recordQQVerifyConclusion(
                                "换type\(altType)后成")
                            resolvedBySwap = true
                        } else if swapOutcome == .unknown {
                            Self.recordQQVerifyConclusion(
                                "写后复查 未知")
                            resolvedBySwap = true
                        }
                    }
                    // v64（任务一）：歌单路两试（存值 + 换
                    // type）都未翻转 → 第三级 SongFavWrite
                    // 兜底（函数定义在复查段前）。它内部逐
                    // 形发写 + 复查、成功时已自记结论，这里
                    // 只收布尔结论。
                    if !resolvedBySwap {
                        resolvedBySwap =
                            await songFavDeleteFallback()
                    }
                }
                if !resolvedBySwap {
                    Self.recordQQVerifyConclusion("写后复查 未变")
                    if !collected {
                        // v65（任务一）：Del 转待定——v63
                        // 设备实证删除是分钟级延迟落库，即时
                        // 复查未变是窗口太短、不是失败。此处
                        // 不抛错：调用方不回滚爱心、不弹错误
                        // 提示，登记待定删除交后台对账循环
                        // （qqPendingReconcileLoop）在约 2 分
                        // 钟内复查收尾：落库摘待定，超时才
                        // 回滚 + 提示。
                        Self.registerQQPendingDelete(song: song)
                        return
                    }
                    // v65（任务一追加②）：Add 三拍未中同
                    // 样转待定——不抛错、不回滚：待定收藏
                    // 已在写被接受时登记，保持在列交慢收
                    // 敛确认或超时收尾。
                    return
                }
            }
        case .kugou:
            // v89（二期）：酷狗收藏真写——KugouClient.setCollected
            // （认领喜欢单 → add_song / 按 fileid delete_songs →

            // 对账 + 失败回滚/提示通路，不进 QQ 写门闩。半登录
            // （无 token）在 client 内如实抛「需完整登录」。
            guard let session = SessionStore.shared.session(for: .kugou),
                  SessionStore.shared.isLoggedIn(.kugou) else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.favorite", code: -3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "未登录\(song.source.displayName)，请先在设置页登录"]
                ))
            }
            try await KugouClient.shared.setCollected(
                song: song, collected: collected, session: session
            )
        case .qishui:
            // v140：汽水收藏真写——SodaClient.setCollected
            // （写 + 全量复查确认，未确认抛「未确认」
            // 不回滚，口径同安卓）。
            guard let session = SessionStore.shared.session(for: .qishui),
                  SessionStore.shared.isLoggedIn(.qishui) else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.favorite", code: -3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "未登录\(song.source.displayName)，请先在设置页登录"]
                ))
            }
            try await SodaClient.shared.setCollected(
                song: song, collected: collected, session: session
            )
        case .kugouLite:
            guard let session = SessionStore.shared.session(for: .kugouLite),
                  SessionStore.shared.isLoggedIn(.kugouLite) else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.favorite", code: -3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "未登录\(song.source.displayName)，请先在设置页登录"]
                ))
            }
            try await KugouLiteClient.shared.setCollected(
                song: song, collected: collected, session: session
            )
        case .migu:
            guard let session = SessionStore.shared.session(for: .migu),
                  SessionStore.shared.isLoggedIn(.migu) else {
                throw SourceError.network(NSError(
                    domain: "JuheMusic.favorite", code: -3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "未登录\(song.source.displayName)，请先在设置页登录"]
                ))
            }
            try await MiguClient.shared.setCollected(
                song: song, collected: collected, session: session
            )
        }
    }

    /// v62（任务二）：QQ 单曲收藏状态查询（写前短路与写后
    /// 复查共用）——iOS 没有安卓 songFavoriteStatuses 那种
    /// 单曲状态读接口，兜底用一次绕缓存的 DissInfo 全量现
    /// 拉（qqLikedSongsViaDissFresh 直调、不读 60 秒短缓
    /// 存，另绑 bypassResponseCache 防 URLCache 端回旧响
    /// 应）按双键判成员：Song.id（mid）或数字 id 任一命中
    /// 即在收藏内（与交集裁剪的 lastDissSet 同口径）。拉
    /// 不到 / 空集 → nil（未知，调用方不据此拦写、也不据
    /// 此判失败）；v82 起缺 encryptUin（网页收割会话）改
    /// 用网页资产口快照判成员（见函数内回退），不再恒 nil。
    private func qqFavoriteMembership(
        session: MusicSession, song: Song
    ) async -> Bool? {
        if let songs = await qqFreshDissSongs(session: session) {
            return qqIsMember(song, in: songs)
        }
        // v82：encryptUin 缺失（网页收割会话，DissInfo 路
        // 整体不可用）时改用网页资产口快照判成员——资产口
        // 本就是强一致源（设计单 A.4 对策）。Diss 路保持
        // 优先：encryptUin 在场但现拉失败仍回 nil（未知），
        // 旧口径不变。
        guard (session.qqEncryptUin ?? "").isEmpty,
              let snapshot = await qqWebAssetSnapshot(
                session: session)
        else { return nil }
        return qqIsMember(song, in: snapshot)
    }

    /// v82：网页资产口成员快照——收割会话（无 encryptUin）
    /// 的成员判定源：绕缓存现拉 qqLikedSongsViaWebAsset
    /// （与 Diss 现拉同口径防旧响应），解析出的 songs 与
    /// 条目 ID 全集一并带回（解析瘦身、只提得出 ID 时
    /// ids 仍是强一致全集）。两样都空 → nil（未知）。
    private func qqWebAssetSnapshot(
        session: MusicSession
    ) async -> (songs: [Song], ids: Set<String>)? {
        let web = await Self.$bypassResponseCache.withValue(true) {
            await qqLikedSongsViaWebAsset(session: session)
        }
        let ids = Set(web.ids)
        if let result = web.result {
            return (result.songs, ids)
        }
        guard !ids.isEmpty else { return nil }
        return ([], ids)
    }

    /// v82：快照双口径成员判定——先 songs 双键（与
    /// qqIsMember 原口径一致），再 ID 全集（Song.id /
    /// 数字 id 任一命中）。
    private func qqIsMember(
        _ song: Song, in snapshot: (songs: [Song], ids: Set<String>)
    ) -> Bool {
        if qqIsMember(song, in: snapshot.songs) { return true }
        if snapshot.ids.contains(song.id) { return true }
        if let numeric = song.qqNumericId,
           snapshot.ids.contains(String(numeric)) {
            return true
        }
        return false
    }

    /// v65（任务一）：绕缓存 DissInfo 现拉快照——
    /// qqFavoriteMembership 与待定删除对账循环共用（循环
    /// 每轮只拉一次、判全部待定条目）。拉不到 / 空集 /
    /// 缺 encryptUin → nil（未知）。
    /// v86：放行口径改认 qqDissEncryptUin 解析结果——会话
    /// 直存或保险库回填任一有值即可（收割会话靠保险库
    /// 复活 Diss 路）；无 enc 裸拉备路只在喜欢拉取本路，
    /// 本快照不跟。
    private func qqFreshDissSongs(
        session: MusicSession
    ) async -> [Song]? {
        guard qqDissEncryptUin(session: session).value != nil
        else { return nil }
        let fresh = await Self.$bypassResponseCache.withValue(true) {
            await qqLikedSongsViaDissFresh(session: session)
        }
        guard !fresh.songs.isEmpty else { return nil }
        return fresh.songs
    }

    /// 双键成员判定：Song.id（mid）或数字 id 任一命中即
    /// 在收藏内（与 qqFavoriteMembership 原口径一致）。
    private func qqIsMember(_ song: Song, in songs: [Song]) -> Bool {
        let numericText = song.qqNumericId.map(String.init)
        return songs.contains { candidate in
            if candidate.id == song.id { return true }
            if let numericText,
               candidate.qqNumericId.map(String.init) == numericText {
                return true
            }
            return false
        }
    }

    /// v63（任务二②）：写后复查的原始结果——只查不判、不
    /// 记探针，结论由调用方按场景落（首查与换 type 后再查
    /// 的结论文案不同）。delays 逐个静置后各查一次：任一
    /// 次查到目标态 = flipped；至少一次拿到确定值且始终
    /// 未翻转 = unchanged；全部查不到（DissInfo 拉取失
    /// 败、无法判定）= unknown。
    private enum QQVerifyOutcome {
        case flipped, unchanged, unknown
    }

    /// v65（任务一追加②）：startedAt 非空时，翻转回带自
    /// 该时刻起的落库用时（「落库用时≈Xs」探针用）。
    private func qqVerifyFavoriteOutcome(
        session: MusicSession, song: Song, target: Bool,
        delays: [UInt64], startedAt: Date? = nil
    ) async -> (outcome: QQVerifyOutcome, elapsed: TimeInterval?) {
        var sawDefinite = false
        for delay in delays {
            try? await Task.sleep(nanoseconds: delay)
            guard let membership = await qqFavoriteMembership(
                session: session, song: song
            ) else { continue }
            sawDefinite = true
            if membership == target {
                return (.flipped, startedAt.map {
                    Date().timeIntervalSince($0)
                })
            }
        }
        return (sawDefinite ? .unchanged : .unknown, nil)
    }

    /// v60（任务一）：QQ 写重试前的凭证刷新——从入参会话出发：
    /// ① 换成 SessionStore 最新快照（登录层可能刚刷新过）；
    /// ② 把 API 专用会话 Cookie 罐里 qq.com 域本程累积的
    /// Cookie 合并进 credential 串：同名键以罐为准、罐里独有
    /// 的键按序追加、其余保持原序——服务端在读写响应里轮换
    /// qm_keyst / qqmusic_key 等键时，罐里是新值、登录快照
    /// 还是旧值，是首试吃 code=2001 的头号嫌疑；写路的
    /// authst（qqUserDataComm 从 credential 反解 musickey）
    /// 与网页口 g_tk 都由 credential 现算，合并后自动更新。
    /// 罐里若带新 musickey，一并更新直存字段 qqMusicKey
    /// （vkey 的 authst 来源，保持一致）。罐为空时只剩快照
    /// 重读（与 v40 等价，重试另有静置兜底，见 setFavorite）。
    private static func refreshedQQSession(
        from session: MusicSession
    ) -> MusicSession {
        var refreshed = SessionStore.shared.session(for: .qq) ?? session
        guard let storage = apiSession.configuration.httpCookieStorage
        else { return refreshed }
        var jar: [String: String] = [:]
        var jarOrder: [String] = []
        for host in ["https://u.y.qq.com/", "https://y.qq.com/"] {
            guard let url = URL(string: host) else { continue }
            for cookie in storage.cookies(for: url) ?? [] {
                if jar[cookie.name] == nil {
                    jarOrder.append(cookie.name)
                }
                jar[cookie.name] = cookie.value
            }
        }
        guard !jar.isEmpty else { return refreshed }
        let jarMusicKey = jar["qm_keyst"] ?? jar["qqmusic_key"]
        var pairs: [(name: String, value: String)] = []
        for part in (refreshed.credential ?? "").split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq])
            let value = String(trimmed[trimmed.index(after: eq)...])
            if let fresh = jar[name] {
                pairs.append((name, fresh))
                _ = jar.removeValue(forKey: name)
            } else {
                pairs.append((name, value))
            }
        }
        for name in jarOrder {
            if let value = jar[name] { pairs.append((name, value)) }
        }
        refreshed.credential = pairs
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
        if let jarMusicKey, !jarMusicKey.isEmpty {
            refreshed.qqMusicKey = jarMusicKey
        }
        return refreshed
    }

    /// v60（任务一）：从 qqCGICall 的失败文案里提取服务端
    /// code（形如「服务端 code=2001」），探针记最终 code 用；
    /// 其余失败形态（非 JSON / 缺字段等）返回 nil。
    private static func qqCodeFromFailure(_ failure: String?) -> Int? {
        guard let failure, failure.hasPrefix("服务端 code=") else {
            return nil
        }
        return Int(failure.dropFirst("服务端 code=".count))
    }

    /// 网易云盘歌曲（ITEM J）：EAPI /api/v1/cloud/get（探针实证：
    /// 游客回 301 须登录，端点形状成立）。响应 data 数组逐项取
    /// simpleSong 走标准歌曲解析；播放仍是普通网易歌（source 不
    /// 变、取址走既有网易正路），只把显示来源标成「网易云盘」。
    /// 云盘条目的 addTime 若合法则作收藏时间参与合并排序。
    func neteaseCloudSongs(
        session: MusicSession
    ) async -> (songs: [Song], failure: String?) {
        guard let json = await neteaseEAPIJSON(
            apiPath: "/api/v1/cloud/get",
            payload: ["limit": 200, "offset": 0],
            session: session
        ) else {
            return ([], "云盘拉取失败：\(lastNeteaseEAPIProblem ?? "无响应")")
        }
        guard (json["code"] as? Int) == 200 else {
            let code = (json["code"] as? Int) ?? -1
            let message = (json["message"] as? String)
                ?? (json["msg"] as? String) ?? ""
            return ([], "云盘拉取失败：服务端 code \(code)"
                + (message.isEmpty ? "" : "：\(message)"))
        }
        guard let items = json["data"] as? [[String: Any]] else {
            return ([], "云盘拉取失败：响应无歌曲数组")
        }
        let songs = items.compactMap { item -> Song? in
            let simple = (item["simpleSong"] as? [String: Any]) ?? item
            guard var song = Song(from: simple, source: .netease) else {
                return nil
            }
            song.sourceLabel = "网易云盘"
            if song.favoriteTime == nil, let rawAddTime = item["addTime"] {
                let addTime = Song.extractFavoriteTime(
                    from: [["added_at": rawAddTime]]
                )
                if addTime != 0 { song.favoriteTime = addTime }
            }
            return song
        }
        return (songs, nil)
    }

    /// 占位行：某平台某区内容需登录而未登录时明示（点按无动作）。
    private static func loginPlaceholder(
        source: MusicSource, area: String
    ) -> RecommendationItem {
        RecommendationItem(
            title: "\(area)（\(source.displayName)）",
            subtitle: "登录\(source.displayName)后可见",
            song: nil, keyword: nil, playlist: nil,
            isPlaceholder: true, sourceTag: source.displayName
        )
    }

    /// 拉一个推荐歌单的全部歌曲（点开推荐歌单时调用）。
    /// v59（任务二）：整个详情取数包进绕缓存绑定——QQ（perform）

    /// 执行点都认 bypassResponseCache，一处绑定三路生效；与
    /// 喜欢槽同口径，歌单详情不再吃本地/远端缓存的旧响应。
    func playlistSongs(
        ref: PlaylistRef, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
        ) async -> [Song] {
        await Self.$bypassResponseCache.withValue(true) {
            await playlistSongsImpl(
                ref: ref, qqSession: qqSession,
                neteaseSession: neteaseSession,
                kugouSession: kugouSession
            )
        }
    }

    private func playlistSongsImpl(
        ref: PlaylistRef, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
        ) async -> [Song] {
        switch ref.source {
        case .qq:
            guard let qqSession else { return [] }
            var collected: [Song] = []
            var begin = 0
            for _ in 0..<10 {
                var param: [String: Any] = [
                    "disstid": Int(ref.id) ?? 0, "tag": true,
                    "song_begin": begin, "song_num": 100,
                    "userinfo": true, "orderlist": true, "onlysonglist": true,
                ]
                if let encryptUin = qqSession.qqEncryptUin, !encryptUin.isEmpty {
                    param["enc_host_uin"] = encryptUin
                }
                let result = await qqCGICall(
                    module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
                    param: param, session: qqSession
                )
                guard let data = result.data else { break }
                // v25（审计 D 同款）：续页看 hasmore + 原始条数，不拿
                // 解析后条数比页长（同 qqLikedSongs 的误杀缺陷）。
                let rawCount = (data["songlist"] as? [[String: Any]])?.count ?? 0
                let page = Self.qqSongs(fromDissData: data)
                collected += page
                begin += 100
                let hasMore = (data["hasmore"] as? Bool)
                    ?? ((data["hasmore"] as? Int) == 1)
                if !hasMore || rawCount == 0 { break }
            }
            return collected
        case .netease:
            // v24（工作流 C，审计 C.2/C.4-1）：详情改走官方 EAPI 游客
            // 直连（与工作流 B 匿名取址同通道，歌单详情是公开端点）。
            // v23 走中继 ncm/playlist/detail，该路由要登录态——本机未
            // 登录时必 401 返回空，正是推荐歌单点不开的根因。
            // v25（审计 E/F.2）：回落也不再走中继（数据库故障、全线
            // 500）——游客路拉空且有会话时，改走带会话 Cookie 的
            // EAPI 直连同端点（私有歌单靠会话才读得到）。
            if let songs = await neteaseEAPIPlaylistSongs(id: ref.id),
               !songs.isEmpty {
                return songs
            }
            guard let neteaseSession else { return [] }
            return await neteaseEAPIPlaylistSongs(
                id: ref.id, session: neteaseSession
            ) ?? []
        case .kugou:
            // v134：酷狗推荐歌单点开——global_collection_id
            // 拉歌（KugouClient.playlistSongs，安卓网关）。
            guard let kugouSession else { return [] }
            return (try? await KugouClient.shared.playlistSongs(
                globalCollectionID: ref.id,
                session: kugouSession)) ?? []
        case .qishui:
            // v140：汽水推荐歌单点开（PC 私密路→公开路
            // 兜底，会话内部取）。
            let sodaSession = SessionStore.shared
                .session(for: .qishui)
            return (try? await SodaClient.shared.playlistSongs(
                playlistID: ref.id, session: sodaSession)) ?? []
        case .kugouLite, .migu:
            // 第三方不展示推荐歌单，无歌单点开路。
            return []
        }
    }

    /// v24：网易歌单详情官方 EAPI 直连（游客 deviceId、无登录 Cookie）：
    /// POST /api/v6/playlist/detail，payload {id, n: 100000, s: 8}。
    /// 响应 {code: 200, playlist: {tracks: [...]}}，Song 解析不变。
    /// 任何一步失败返回 nil，调用方决定回落。
    /// v25：收敛到 neteaseEAPIJSON 通用口，并加带会话版（会话 Cookie
    /// 并入 header，读私有歌单用）；游客版构造与 v24 逐项一致
    /// （审计 E 已实测此构造对公开歌单免会话可用）。
    private func neteaseEAPIPlaylistSongs(id: String) async -> [Song]? {
        await neteaseEAPIPlaylistSongs(id: id, session: nil)
    }

    private func neteaseEAPIPlaylistSongs(
        id: String, session: MusicSession?
    ) async -> [Song]? {
        await neteaseEAPIPlaylistDetail(id: id, session: session)?.songs
    }

    /// v59（任务五）：歌单详情连 trackIds 一起拿——v6 详情响应
    /// 的 playlist.trackIds 是 [{id, at}] 全量入单清单（at =
    /// 该曲被加入歌单的时刻、毫秒），tracks 曲目对象本身不带
    /// 逐曲时间，此前整份丢弃、网易喜欢时间恒空。回带
    /// trackTimes（id → at 原值）与 note（无 trackIds / 无 at
    /// 时如实记因，供 neteaseLibrary 拼进诊断定论）。
    private func neteaseEAPIPlaylistDetail(
        id: String, session: MusicSession?
    ) async -> (songs: [Song], trackTimes: [String: Int64],
                note: String)? {
        guard let json = await neteaseEAPIJSON(
            apiPath: "/api/v6/playlist/detail",
            payload: ["id": id, "n": 100000, "s": 8],
            session: session
        ), (json["code"] as? Int) == 200,
           let playlist = json["playlist"] as? [String: Any],
           let tracks = playlist["tracks"] as? [[String: Any]] else {
            return nil
        }
        let songs = tracks.compactMap {
            Song(from: $0, source: .netease)
        }
        guard let trackIds = playlist["trackIds"] as? [[String: Any]],
              !trackIds.isEmpty else {
            return (songs, [:], "trackIds无at")
        }
        var times: [String: Int64] = [:]
        for element in trackIds {
            var idText: String?
            if let number = element["id"] as? NSNumber {
                idText = number.stringValue
            } else if let text = element["id"] as? String {
                idText = text
            }
            guard let idText,
                  let validated = Self.validatedFavoriteMillis(
                      element["at"]
                  ) else { continue }
            times[idText] = validated
        }
        return (songs, times,
                times.isEmpty ? "trackIds无at" : "")
    }

    /// v59：收藏时间原值合法性校验（毫秒口径）——NSNumber /
    /// 数字字符串都认，秒级自动 ×1000，合法窗口
    /// [2000-01-01, 明天]（与 Song.extractFavoriteTime 同窗）；
    /// 不合法返回 nil。Int64 转换全程走 Double 中转防溢出。
    static func validatedFavoriteMillis(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        let value: Double?
        if let number = raw as? NSNumber {
            value = number.doubleValue
        } else if let text = raw as? String {
            value = Double(text)
        } else { value = nil }
        guard var v = value, v > 0 else { return nil }
        if v >= 946_684_800, v < 4_102_444_801 { v *= 1000 }
        let nowMs = Date().timeIntervalSince1970 * 1000
        guard v >= 946_684_800_000, v <= nowMs + 86_400_000 else {
            return nil
        }
        return Int64(v)
    }

    /// QQ 推荐歌单（安卓 recommendedPlaylists 原样）：cgi
    /// music.playlist.PlaylistSquare / GetRecommendFeed，param
    /// {From: 0, Size: 20}；响应 data 的 List/songlists/v_playlist/playlists
    /// 任一数组为歌单列表，条目按 normalizeFeedPlaylist 同款字段归一。
    private func qqRecommendedPlaylists(
        session: MusicSession
    ) async -> (items: [RecommendationItem], diagnostic: String) {
        let result = await qqCGICall(
            module: "music.playlist.PlaylistSquare", method: "GetRecommendFeed",
            param: ["From": 0, "Size": 20],
            session: session
        )
        guard let data = result.data else {
            return ([], "推荐歌单失败：\(result.failure ?? "未知原因")")
        }
        var rawList: [[String: Any]] = []
        for key in ["List", "songlists", "v_playlist", "playlists"] {
            if let arr = data[key] as? [[String: Any]] { rawList = arr; break }
        }
        let items = rawList.compactMap { entry -> RecommendationItem? in
            // v25（审计 F.1）：解包改安卓 normalizeFeedPlaylist 同款
            // 两级下钻——先取 Playlist 壳，再在壳里取 basic，真值
            // （tid/title）都在 Playlist.basic 里。v24 写成
            // Playlist ?? basic ?? entry，有壳时停在壳层读不到值，
            // 守卫（id 与标题非空）把每一条都丢弃 → 恒报 0 个。
            var dict = (entry["Playlist"] as? [String: Any]) ?? entry
            dict = (dict["basic"] as? [String: Any]) ?? dict
            var id: String?
            for key in ["tid", "id", "dissid"] {
                if let value = dict[key] as? String, !value.isEmpty { id = value; break }
                if let value = dict[key] as? Int, value > 0 { id = String(value); break }
            }
            let title = (dict["title"] as? String) ?? (dict["name"] as? String) ?? ""
            guard let id, !title.isEmpty else { return nil }
            var subtitle = (dict["subtitle"] as? String)
                ?? (dict["description"] as? String)
            if subtitle == nil,
               let creator = dict["creator"] as? [String: Any] {
                subtitle = (creator["nick"] as? String)
                    ?? (creator["nickname"] as? String)
            }
            return RecommendationItem(
                title: title, subtitle: subtitle, song: nil, keyword: nil,
                playlist: PlaylistRef(source: .qq, id: id, title: title)
            )
        }
        return (items, "推荐歌单成功：\(items.count) 个")
    }

    // v25（审计 F.2）：原 neteaseRelayJSON（中继 GET 通用口）已删除——
    // 网易全部读路改 EAPI 直连后无任何调用方；中继只剩 LoginService
    // 的 ncmbind 登录通道还在用（那是它不可替代的一项）。

    /// 网易每日推荐（需登录）。
    /// v25（审计 F.2）：改直连官方 EAPI /api/v3/discovery/recommend/songs
    /// （安卓网关同款），会话 Cookie 并入 EAPI header，不再经中继
    /// ncm/recommend/songs（中继数据库故障 500）。响应
    /// {data:{dailySongs:[...]}} 与中继透传形状一致，解析不变。
    private func neteaseDailySongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        guard let json = await neteaseEAPIJSON(
            apiPath: "/api/v3/discovery/recommend/songs",
            payload: [:], session: session
        ), (json["code"] as? Int) == 200,
           let data = json["data"] as? [String: Any],
           let daily = data["dailySongs"] as? [[String: Any]] else {
            return ([], "每日推荐失败：直连未返回数据（会话可能已失效）")
        }
        let songs = daily.compactMap { Song(from: $0, source: .netease) }
        return (songs, "每日推荐成功：\(songs.count) 首")
    }

    /// 网易推荐歌单（需登录）。
    /// v25（审计 E）：列表改直连官方 EAPI
    /// /api/v1/discovery/recommend/resource（安卓网关同款），不再经
    /// 中继 ncm/personalized——中继 500 后首页根本渲染不出网易歌单
    /// 条目，「点不动」的真死点在这里（点击链路与详情直连本身没
    /// 问题，审计 E 已实测）。响应条目在 data（兼容 result）数组里，
    /// 字段 id/name/copywriter/playcount 与旧 personalized 同名族。
    /// v26（审计 §3/E2）：v25 写死 session: nil 是错的——该接口按
    /// 设计要登录（游客同构造实测回 code=301「未登录」，无 data），
    /// 不是解析错。改透传当前网易会话（与 neteaseDailySongs 同款）；
    /// 未登录由 homeFeed 给占位，不再走到这里报失败。
    private func neteaseRecommendedPlaylists(
        session: MusicSession
    ) async -> (items: [RecommendationItem], diagnostic: String) {
        // v35（ITEM E 定因）：响应里的歌单数组在顶层键 `recommend`
        // 下（recommend/resource 的固定形状），此前只查 data/result
        // 两个键——code=200 也解不出数组，恒回空、浮窗里只剩标题。
        // 现按 recommend → data(数组) → data.recommend → result 顺序
        // 全查一遍；再失败时把 code 与顶层键写进诊断，不再泛化吞掉。
        guard let json = await neteaseEAPIJSON(
            apiPath: "/api/v1/discovery/recommend/resource",
            payload: [:], session: session
        ) else {
            return ([], "推荐歌单失败：\(lastNeteaseEAPIProblem ?? "无响应")")
        }
        guard (json["code"] as? Int) == 200 else {
            let code = (json["code"] as? Int) ?? -1
            let message = (json["message"] as? String)
                ?? (json["msg"] as? String) ?? ""
            return ([], "推荐歌单失败：服务端 code \(code)"
                + (message.isEmpty ? "" : "：\(message)"))
        }
        let dataDict = json["data"] as? [String: Any]
        guard let result = (json["recommend"] as? [[String: Any]])
            ?? (json["data"] as? [[String: Any]])
            ?? (dataDict?["recommend"] as? [[String: Any]])
            ?? (json["result"] as? [[String: Any]]) else {
            let keys = json.keys.sorted().joined(separator: ",")
            return ([], "推荐歌单失败：响应无歌单数组（顶层键：\(keys)）")
        }
        let items = result.compactMap { entry -> RecommendationItem? in
            var id: String?
            if let value = entry["id"] as? Int { id = String(value) }
            else if let value = entry["id"] as? String { id = value }
            let title = (entry["name"] as? String) ?? ""
            guard let id, !title.isEmpty else { return nil }
            let subtitle = (entry["copywriter"] as? String)
                ?? (entry["playcount"] as? Int).map { "\($0) 次播放" }
                ?? (entry["playCount"] as? Int).map { "\($0) 次播放" }
            return RecommendationItem(
                title: title, subtitle: subtitle, song: nil, keyword: nil,
                playlist: PlaylistRef(source: .netease, id: id, title: title)
            )
        }
        return (items, "推荐歌单成功：\(items.count) 个")
    }

    /// v26（审计 §4.2）：拉一次 /api/user/playlist 全量列表，原始
    /// 条目数组交回调用方复用——我喜欢取第一张、收藏歌单按
    /// subscribed 过滤，零额外请求。失败返回 nil + 原因（不带
    /// 业务前缀，调用方按各自区名拼诊断）。
    private func neteaseUserPlaylists(
        session: MusicSession
    ) async -> (playlists: [[String: Any]]?, failure: String) {
        let uid = session.accountID
        guard !uid.isEmpty, uid != "netease" else {
            return (nil, "会话缺少用户 id，请重新登录网易云")
        }
        guard let listJSON = await neteaseEAPIJSON(
            apiPath: "/api/user/playlist",
            payload: ["uid": uid, "limit": 1000, "offset": 0],
            session: session
        ), (listJSON["code"] as? Int) == 200,
           let playlists = listJSON["playlist"] as? [[String: Any]] else {
            return (nil, "未取到用户歌单（会话可能已失效）")
        }
        return (playlists, "")
    }

    /// v48：网易我喜欢强一致源——likelist 专用口（Web 端读喜欢
    /// id 全集的 /song/like/list，EAPI 等价 apiPath 见
    /// V48-NOTES 选型）拿 id 全集，再 /api/v3/song/detail 按
    /// 500 一批补全成 Song，并按 likelist 的 id 顺序重排（不
    /// 依赖详情口返回序）。任一环失败（请求 nil / code 非 200 /
    /// ids 空 / 详情批失败或解析 0）返回 nil，调用方整条回退
    /// 歌单路，不半路混用。likelist 无时间戳：补全的歌
    /// favoriteTime 为 nil，按既有合并规则以网易块序参与排序。
    /// v51：失败不再吞成 nil——回 (nil, reason)，reason 一句
    /// 话点名死在哪一环（uid / 请求 / code / ids / 详情），
    /// 调用方拼进回退诊断，设备截图可直接判读；id 提取改走
    /// neteaseLikelistIDs 多候选（顶层 ids / data.ids /
    /// data.list / data 数组 / likelist 等键；元素认 NSNumber
    /// / String / 对象取 id），别因键名猜错误判空。
    /// v52：likelist 改走变体级联（v51 设备实证现行叫法
    /// code=404——/api/song/like/list 在 interfacepc 的 EAPI
    /// 路径空间不存在，v48「weapi 与 eapi 共用路径空间」的
    /// 选型假设证伪）：① weapi（music.163.com/weapi/song/
    /// like/list，Web 前端真实叫法，V48-NOTES 在案）②
    /// eapi移动（同一 EAPI 构造换 interface.music.163.com
    /// 移动网关）③ eapiPC（现行 interfacepc，垫底）。第一
    /// 个 code ≠ 404 且 ids 非空的变体胜出；成功时 reason
    /// = 胜出变体名（调用方拼进成功诊断），全灭时 reason =
    /// 各变体 code 串（如 weapi404·移404·PC404）。胜出后
    /// 详情补全与按序重排不动，详情段失败原因前冠变体名。
    /// v53：三变体设备全 404——共同因素只剩路径串与 uid：
    /// 级联加第 4 变体 eapiV1（/api/v1/song/like/list 走
    /// eapi 移动，公开客户端 v1 路径族有据，无据不另造）；
    /// weapi 变体补 URL query 的 csrf_token（neteaseWEAPI
    /// JSON 内）；全灭 reason 尾拼 uid 形态（uid N位/非数
    /// N字）。仍全灭就保持歌单回退，本版到此为止。
    private func neteaseLikedViaLikelist(
        session: MusicSession
    ) async -> (songs: [Song]?, reason: String) {
        let uid = session.accountID
        guard !uid.isEmpty, uid != "netease" else {
            return (nil, "uid空")
        }
        let apiPath = "/api/song/like/list"
        // v53：uid 形态记进全灭探针（纯数字记位数、否则记
        // 非数长度）——三变体同路径同 uid 全 404 时，共同
        // 因素只剩路径串与 uid 本身，先把 uid 形变排除掉。
        let uidDesc = uid.allSatisfy { $0 >= "0" && $0 <= "9" }
            ? "uid \(uid.count)位" : "uid 非数\(uid.count)字"
        var notes: [String] = []
        var winIDs: [String] = []
        var winName = ""
        let variants: [(tag: String, name: String,
                        call: () async -> [String: Any]?)] = [
            ("weapi", "weapi", {
                await self.neteaseWEAPIJSON(
                    apiPath: apiPath, payload: ["uid": uid],
                    session: session
                )
            }),
            ("移", "eapi移动", {
                await self.neteaseEAPIJSON(
                    apiPath: apiPath, payload: ["uid": uid],
                    session: session,
                    host: "interface.music.163.com"
                )
            }),
            ("v1移", "eapiV1", {
                await self.neteaseEAPIJSON(
                    apiPath: "/api/v1/song/like/list",
                    payload: ["uid": uid],
                    session: session,
                    host: "interface.music.163.com"
                )
            }),
            ("PC", "eapiPC", {
                await self.neteaseEAPIJSON(
                    apiPath: apiPath, payload: ["uid": uid],
                    session: session
                )
            }),
        ]
        for variant in variants {
            let json = await variant.call()
            guard let json else {
                let problem = lastNeteaseEAPIProblem ?? ""
                let short: String
                if problem.hasPrefix("HTTP ") {
                    short = String(problem.dropFirst(5))
                } else if problem == "请求超时" {
                    short = "超时"
                } else {
                    short = "无"
                }
                notes.append(variant.tag + short)
                continue
            }
            let code = json["code"] as? Int
            notes.append(variant.tag
                + (code.map(String.init) ?? "无"))
            let found = Self.neteaseLikelistIDs(from: json)
            if code != 404, !found.isEmpty {
                winIDs = found
                winName = variant.name
                break
            }
        }
        guard !winIDs.isEmpty else {
            return (nil, notes.joined(separator: "·")
                + "；" + uidDesc)
        }
        let ids = winIDs
        var byID: [String: Song] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            let cValue = "[" + chunk.map { id in
                if let number = Int(id) { return "{\"id\":\(number)}" }
                return "{\"id\":\"\(id)\"}"
            }.joined(separator: ",") + "]"
            guard let detail = await neteaseEAPIJSON(
                apiPath: "/api/v3/song/detail",
                payload: ["c": cValue],
                session: session
            ) else {
                return (nil, "\(winName)·详情请求失败")
            }
            let detailCode = detail["code"] as? Int
            guard detailCode == 200,
                  let songs = detail["songs"] as? [[String: Any]] else {
                return (nil, "\(winName)·详情code="
                    + "\(detailCode.map(String.init) ?? "无")")
            }
            for dict in songs {
                if let song = Song(from: dict, source: .netease) {
                    byID[song.id] = song
                }
            }
        }
        let ordered = ids.compactMap { byID[$0] }
        guard !ordered.isEmpty else {
            return (nil, "\(winName)·补全0/\(ids.count)")
        }
        return (ordered, winName)
    }

    /// v51：likelist 响应里 id 全集的多候选提取——候选数组按
    /// 序：顶层 ids、data.ids、data.list、data 本身为数组、
    /// 顶层 likelist/likeIds/songIds/songs；元素认 NSNumber /
    /// String / 对象（取其 id 的 NSNumber/String），首个能提
    /// 出非空集的候选胜出，保序去重。
    private static func neteaseLikelistIDs(
        from json: [String: Any]
    ) -> [String] {
        var arrays: [[Any]] = []
        if let arr = json["ids"] as? [Any] { arrays.append(arr) }
        if let data = json["data"] as? [String: Any] {
            if let arr = data["ids"] as? [Any] { arrays.append(arr) }
            if let arr = data["list"] as? [Any] { arrays.append(arr) }
        }
        if let arr = json["data"] as? [Any] { arrays.append(arr) }
        for key in ["likelist", "likeIds", "songIds", "songs"] {
            if let arr = json[key] as? [Any] { arrays.append(arr) }
        }
        for arr in arrays {
            var out: [String] = []
            var seen: Set<String> = []
            for raw in arr {
                let value: String?
                if let number = raw as? NSNumber {
                    value = number.stringValue
                } else if let text = raw as? String {
                    value = text
                } else if let object = raw as? [String: Any] {
                    if let number = object["id"] as? NSNumber {
                        value = number.stringValue
                    } else if let text = object["id"] as? String {
                        value = text
                    } else { value = nil }
                } else { value = nil }
                if let value, !value.isEmpty,
                   seen.insert(value).inserted {
                    out.append(value)
                }
            }
            if !out.isEmpty { return out }
        }
        return []
    }

    /// v26（审计 §4.2）：网易音乐库一次取回——同一份
    /// /api/user/playlist 响应同时产出我喜欢（第一张歌单拉详情，
    /// 即原 neteaseLikedSongs 逻辑）与收藏歌单（subscribed == true
    /// 过滤；第一张「我喜欢」subscribed=false，不会误入）。
    /// v28：homeFeed 只取用我喜欢部分（首页「收藏歌单」分区已取消，
    /// collected 两项保留在返回值里但不再被消费）。
    /// v25（审计 F.2）背景：读路已直连官方 EAPI（会话 Cookie 由
    /// neteaseEAPIJSON 并入 header，与安卓网关同构），不再经中继。
    /// v48：我喜欢先走 likelist 强一致源（neteaseLikedViaLikelist），
    /// 成功即用它并在诊断标注「likelist N」；失败/空才回退歌单
    /// 路（标注「歌单回退 N」）。likelist 独立于歌单列表请求——
    /// 歌单列表挂了而 likelist 通时，我喜欢仍可发布。
    /// v59：neteaseLibrary 外壳——本体收尾后记收敛对账（实拉
    /// liked 条数 / 歌单列表 trackCount 权威 / ID 集哈希），并
    /// 给喜欢诊断行拼「绕缓存✓」（本程绑了绕缓存 TaskLocal
    /// 才拼，设备截图可证喜欢请求确实没走缓存）。
    private func neteaseLibrary(
        session: MusicSession
    ) async -> (likedSongs: [Song], likedDiagnostic: String,
                collectedItems: [RecommendationItem], collectedDiagnostic: String) {
        let result = await neteaseLibraryImpl(session: session)
        lastLikedSlotStatus["ne"] = LikedSlotStatus(
            fetched: result.likedSongs.count,
            authority: lastNEAuthority,
            idHash: Self.idSetHash(result.likedSongs),
            at: Date()
        )
        var diagnostic = result.likedDiagnostic
        if Self.bypassResponseCache {
            diagnostic += " 绕缓存✓"
        }
        return (result.likedSongs, diagnostic,
                result.collectedItems, result.collectedDiagnostic)
    }

    private func neteaseLibraryImpl(
        session: MusicSession
    ) async -> (likedSongs: [Song], likedDiagnostic: String,
                collectedItems: [RecommendationItem], collectedDiagnostic: String) {
        let likelist = await neteaseLikedViaLikelist(session: session)
        let likelistSongs = likelist.songs
        let (playlists, listFailure) = await neteaseUserPlaylists(session: session)
        // v59：喜欢歌单 trackCount = 网易收敛权威计数（与指纹
        // 同源）；列表没拿到即置 nil——别让上一程的旧权威配
        // 本程的实拉数误判未收敛。
        if let playlists {
            lastNEAuthority = (playlists.first?["trackCount"] as? Int)
        } else {
            lastNEAuthority = nil
        }
        guard let playlists else {
            if let likelistSongs {
                return (likelistSongs,
                        "我喜欢成功：\(likelistSongs.count) 首（likelist \(likelistSongs.count)·\(likelist.reason)）",
                        [], "收藏歌单失败：\(listFailure)")
            }
            return ([], "我喜欢失败：\(listFailure)",
                    [], "收藏歌单失败：\(listFailure)")
        }
        let collected = playlists.compactMap { entry -> RecommendationItem? in
            let subscribed = (entry["subscribed"] as? Bool)
                ?? ((entry["subscribed"] as? Int) == 1)
            guard subscribed else { return nil }
            var id: String?
            if let value = entry["id"] as? Int { id = String(value) }
            else if let value = entry["id"] as? String { id = value }
            let title = (entry["name"] as? String) ?? ""
            guard let id, !title.isEmpty else { return nil }
            let count = entry["trackCount"] as? Int
            return RecommendationItem(
                title: title,
                subtitle: count.map { "\($0) 首" },
                song: nil, keyword: nil,
                playlist: PlaylistRef(source: .netease, id: id, title: title)
            )
        }
        let collectedDiagnostic = "收藏歌单成功：\(collected.count) 个"
        // v48：likelist 已拿到就用它（强一致源优先），歌单列表
        // 本身只剩产出收藏歌单与回退两项职责。
        if let likelistSongs {
            return (likelistSongs,
                    "我喜欢成功：\(likelistSongs.count) 首（likelist \(likelistSongs.count)·\(likelist.reason)）",
                    collected, collectedDiagnostic)
        }
        guard let first = playlists.first,
              let playlistID = (first["id"] as? Int).map(String.init)
                ?? (first["id"] as? String) else {
            return ([], "我喜欢失败：未取到用户歌单（会话可能已失效）",
                    collected, collectedDiagnostic)
        }
        guard let detail = await neteaseEAPIPlaylistDetail(
            id: playlistID, session: session
        ) else {
            return ([], "我喜欢失败：歌单详情未返回数据"
                    + "；likelist \(likelist.reason)",
                    collected, collectedDiagnostic)
        }
        // v59（任务五）：trackIds.at 回填逐曲收藏时间——只填
        // 本身没时间的（曲目对象若自带合法时间以它为准）；
        // 回填数与无 at 的如实结论都进诊断，配合组装层拆分
        // 覆盖率「时戳 喜欢a/957 云盘b/22」定论。
        var songs = detail.songs
        var filled = 0
        if !detail.trackTimes.isEmpty {
            songs = songs.map { song in
                guard song.favoriteTime == nil,
                      let at = detail.trackTimes[song.id]
                else { return song }
                var timed = song
                timed.favoriteTime = at
                filled += 1
                return timed
            }
        }
        var note = ""
        if !detail.note.isEmpty {
            note = "；" + detail.note
        } else if filled > 0 {
            note = "；trackIds回填 \(filled)"
        }
        return (songs, "我喜欢成功：\(songs.count) 首（歌单回退 "
                + "\(songs.count)；likelist \(likelist.reason)）"
                + note,
                collected, collectedDiagnostic)
    }

    // v28：QQ 收藏歌单助手（v26 PlaylistFavRead）已随首页「收藏歌单」
    // 分区取消而删除（用户 11-29 11:33）；接口形状记录在 V26-AUDIT §4.1。

    /// 每日推荐（安卓 dailySongs）：先 RecommendFeed 取每日歌单卡的 dissid，
    /// 再用 DissInfo 拉这个歌单的歌。
    private func qqDailySongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        let feed = await qqCGICall(
            module: "music.recommend.RecommendFeed", method: "get_recommend_feed",
            param: [
                "direction": 0, "page": 1,
                "v_cache": [Any](), "v_uniq": [Any](), "s_num": 0,
            ],
            session: session
        )
        guard let feedData = feed.data else {
            return ([], "每日推荐失败：\(feed.failure ?? "未知原因")")
        }
        guard let dissid = Self.qqDailyDissID(from: feedData) else {
            return ([], "每日推荐失败：推荐流里没找到每日歌单卡")
        }
        let diss = await qqDissSongs(disstid: dissid, session: session, limit: 30)
        guard let songs = diss.songs else {
            return ([], "每日推荐失败：歌单 \(dissid) \(diss.failure ?? "未知原因")")
        }
        if songs.isEmpty {
            return ([], "每日推荐失败：歌单 \(dissid) 返回 0 首（可能尚未生成或已过期）")
        }
        return (songs, "每日推荐成功：\(songs.count) 首（歌单 \(dissid)）")
    }

    /// v86（设计变更·统一 QQ 登录）：存量会话显示名回填——
    /// displayName 为空或纯数字（老扫码登录只存了 uin）时，
    /// 在同步程里拉一次资料页昵称并写回存储会话；已有非数字
    /// 名不动手，成功后记账不再重复拉。失败静默（下程再试）。
    private func qqBackfillDisplayNameIfNeeded(
        session: MusicSession
    ) async {
        let current = (session.displayName ?? "")
            .trimmingCharacters(in: .whitespaces)
        let needsFill = current.isEmpty
            || current.allSatisfy({ $0.isNumber })
        guard needsFill,
              qqDisplayNameBackfilledFor != session.accountID
        else { return }
        let uin = session.qqUin ?? session.accountID
        var components = URLComponents(
            string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")
        components?.queryItems = [
            URLQueryItem(name: "cid", value: "205360838"),
            URLQueryItem(name: "userid", value: uin),
            URLQueryItem(name: "reqfrom", value: "1"),
            URLQueryItem(name: "g_tk", value: SourceEndpoints.qqGTk(from: session)),
            URLQueryItem(name: "loginUin", value: uin),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        guard let url = components?.url else { return }
        var request = URLRequest(url: url)
        request.setValue(session.credential,
                         forHTTPHeaderField: "Cookie")
        request.setValue(QQDevice.userAgent,
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await self.session
                .data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any],
              json["code"] as? Int != 1000,
              json["result"] as? Int != 301,
              let creator = (json["data"] as? [String: Any])?["creator"]
                as? [String: Any],
              let nick = creator["nick"] as? String,
              !nick.isEmpty else { return }
        qqDisplayNameBackfilledFor = session.accountID
        var stored = SessionStore.shared.session(for: .qq) ?? session
        stored.displayName = nick
        SessionStore.shared.save(stored)
    }

    /// v59：qqLikedSongs 外壳——本体（qqLikedSongsImpl）之上
    /// 做三件事：① 交集裁剪（任务四，删除加速）；② 收敛对账
    /// 记账（任务一）；③ 诊断拼「绕缓存✓」与 Diss 首条键名
    /// 探针（任务二/五）。
    private func qqLikedSongs(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        await qqBackfillDisplayNameIfNeeded(session: session)
        let result = await qqLikedSongsImpl(session: session)
        var songs = result.songs
        var diagnostic = result.diagnostic
        // ① 交集裁剪：DissInfo 本程全量拉齐（实拉条数 == 其
        // 自报 total）才有资格当基准集；新鲜度——手动路靠
        // forceFreshDiss 保现拉、自动路只认 15 秒内拉的快照。
        // 剔除带一道保护：上次已发布里没有的歌不裁（刚在原
        // 平台新增、Diss 尚未物化的新歌，保住「新增约 3 秒
        // 到达」）；只裁「上次在册、本次 Diss 已无」的——
        // 正是取消后在网页口残留、拖住对齐的那批（权衡见
        // V59-NOTES）。
        if let diss = lastDissSet, diss.complete,
           Self.forceFreshDiss
               || Date().timeIntervalSince(diss.fetchedAt) < 15 {
            let previous = Set(
                (homeLastGood.qqLiked ?? []).map { $0.id }
            )
            let before = songs.count
            songs = songs.filter { song in
                if diss.ids.contains(song.id) { return true }
                if let numeric = song.qqNumericId,
                   diss.ids.contains(String(numeric)) {
                    return true
                }
                return !previous.contains(song.id)
            }
            let removed = before - songs.count
            if removed > 0 || before > 0 {
                diagnostic += " 交集剔\(removed)"
            }
        }
        // v61（任务一）：发布序改 DissInfo 真序——此前发布集
        // 是「网页口前段 + DissInfo 差集补尾」的拼接序，与
        // 服务端收藏时间序（= DissInfo 返回序）不一致，估时
        // 排序的位次输入被拼歪。本程 DissInfo 全量已在补尾
        // / 对齐 / 回退路落进 qqDissCache（同账号、非空才
        // 用）：按其序列给发布集编号重排（双键口径与交集裁
        // 剪同：Song.id + 数字 id，同 id 重复条目共享首位
        // 排名、稳定保序）；不在 DissInfo 中的保持相对顺序
        // 附尾（刚新增、Diss 尚未物化的歌不被甩乱）。只重
        // 排、不增删：交集裁剪结论与下方收敛计数不受影响。
        if let cache = qqDissCache,
           cache.accountID == session.accountID,
           !cache.songs.isEmpty {
            var rank: [String: Int] = [:]
            for (index, dissSong) in cache.songs.enumerated() {
                if rank[dissSong.id] == nil {
                    rank[dissSong.id] = index
                }
                if let numeric = dissSong.qqNumericId,
                   rank[String(numeric)] == nil {
                    rank[String(numeric)] = index
                }
            }
            var decorated: [(Int, Int, Song)] = []
            for (offset, song) in songs.enumerated() {
                let songRank = rank[song.id]
                    ?? song.qqNumericId.flatMap { rank[String($0)] }
                    ?? Int.max
                decorated.append((songRank, offset, song))
            }
            songs = decorated
                .sorted { a, b in
                    a.0 != b.0 ? a.0 < b.0 : a.1 < b.1
                }
                .map { $0.2 }
        }
        // ② 收敛对账（authority = 网页口服务端总数）。
        lastLikedSlotStatus["qq"] = LikedSlotStatus(
            fetched: songs.count,
            authority: lastQQAuthority,
            idHash: Self.idSetHash(songs),
            at: Date()
        )
        // ③ 探针：绕缓存标记 + Diss 首条条目键名（任务五）。
        if Self.bypassResponseCache {
            diagnostic += " 绕缓存✓"
        }
        if !lastDissFirstKeys.isEmpty {
            diagnostic += " Diss首键："
                + String(lastDissFirstKeys.prefix(120))
        }
        // v61（任务一）：序检——网 = 发布基底序（impl 记下
        // 的网页口序前 5）、D = DissInfo 序（缓存前 5）、
        // 发 = 重排后发布序前 5，标题各截 6 字；三者一致
        // 即真序落地，网与 D 不一致即网页口序本身偏离收藏
        // 序（重排正是为修它）。
        var dissTitles = "-"
        if let cache = qqDissCache,
           cache.accountID == session.accountID,
           !cache.songs.isEmpty {
            dissTitles = Self.qqOrderTitles(cache.songs)
        }
        diagnostic += " 序检 网["
            + (lastQQBaseOrderText.isEmpty
                ? "-" : lastQQBaseOrderText)
            + "]·D[" + dissTitles + "]·发["
            + Self.qqOrderTitles(songs) + "]"
        return (songs, diagnostic)
    }

    /// v85：尾补专用 Diss 拉取——首拉为空且发布集已知未满
    /// （总数未知同样重试）时，同程立刻现拉一次（直调
    /// Fresh，绕 60 秒缓存），成功则回写缓存并在尾补段后
    /// 缀「·Diss重试」；再败则把 Fresh 的失败文案截 40 字
    /// 缀成「·Diss败因：…」，不再像旧版只留「DissInfo空」
    /// 四个字、败因无从查（定因见 V85-NOTES：手动程全量
    /// 并发下 Diss 第一页瞬时失败、旧版又把失败文案丢了，
    /// 发布集就少了尾巴，要等发布后收敛循环慢慢补齐）。
    private func qqDissForTail(
        session: MusicSession, publishedCount: Int,
        serverTotal: Int?
    ) async -> (songs: [Song], noteSuffix: String) {
        let first = await qqLikedSongsViaDiss(session: session)
        if !first.songs.isEmpty { return (first.songs, "") }
        if let total = serverTotal, publishedCount >= total {
            return ([], "")
        }
        let retry = await qqLikedSongsViaDissFresh(session: session)
        if !retry.songs.isEmpty {
            qqDissCache = (
                accountID: session.accountID, fetchedAt: Date(),
                songs: retry.songs, diagnostic: retry.diagnostic
            )
            return (retry.songs, "·Diss重试")
        }
        let reason = retry.diagnostic
            .replacingOccurrences(of: "我喜欢失败：", with: "")
        return ([], "·Diss败因：" + String(reason.prefix(40)))
    }

    /// 我喜欢（v49 分发）：先走网页端 fav 资产口强一致源
    /// （qqLikedSongsViaWebAsset），成功即用它并在诊断标注
    /// 「网页口 K」；失败/空才整条回退 DissInfo 歌单路
    /// （qqLikedSongsViaDiss，标注「歌单回退 K」+ 网页口探测
    /// 摘要）。三条入口（qqUserSections / homeFeed /
    /// likedOnlyFeed）都只经本方法，重验/心跳自动走新源
    /// （选型考据见 V49-NOTES）。
    /// v51：网页口条目瘦到只提得出 ID 时（解析 0、ID 非空），
    /// 用 ID 全集对回退结果做成员/顺序对齐补全（ID 集定成员
    /// 与顺序 = 强一致，DissInfo 供详情 = 现有全量解析，与
    /// 网易 likelist 同构；仓内无已实证的 QQ 按 ID 详情口，
    /// 不新造，考据见 V51-NOTES）。采纳门槛：对齐数 ≥ 回退
    /// 数的 90%，防 ID 命名空间对不上时误伤整表。
    /// v54：网页口单发有上限且 sin 似被忽略（v53 设备：原始
    /// 1100/服务端 1125、第二窗重吐）——发布集（补全/对齐）
    /// 之外再按同序前段从 DissInfo 补尾（尾补 +M，见函数内
    /// tailAppend），最早的一批喜欢靠这条回来。
    /// v56：尾补改差集版（见函数内 tailDifference）——v54 的
    /// 按序丢前 rawCovered 条在设备上未生效且未触发时不留
    /// 字样；v56 不再假设同序：DissInfo 全量与发布集做差集
    /// 追加，尾补探针每个出口恒打（补入数/差集空/未触发
    /// 原因）。验收：手动刷新后发布总数 == 服务端总数。
    private func qqLikedSongsImpl(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        let web = await qqLikedSongsViaWebAsset(session: session)
        // v59：网页口服务端总数 = QQ 收敛权威（外壳记账用；
        // 拿不到即 nil，本程不对账）。
        lastQQAuthority = web.serverTotal
        // v56：尾补（差集版，取代 v54 的按序丢前段——v54 在
        // 设备上未生效且页脚无「尾补」字样：触发条件苛刻、
        // 未触发时不留任何字样，无从判读）：拉全 DissInfo
        // 列表，与发布集做差集（发布集没有的、DissInfo 里
        // 有的，按 DissInfo 原序追加），双键去重（Song.id +
        // qqNumericId，与 v54 同口径）。不再假设两路同序、
        // 不再依赖 rawCovered/serverTotal 才触发。探针恒打：
        // 补入数 / 差集空 / 未触发原因，每个出口都带尾补段，
        // 验收口径 = 发布总数 == 网页口服务端总数。
        func tailDifference(
            published: [Song], diss: [Song]
        ) -> (tail: [Song], note: String) {
            if diss.isEmpty {
                return ([], "尾补 未触发：DissInfo空")
            }
            var keys: Set<String> = []
            for song in published {
                keys.insert(song.id)
                if let numeric = song.qqNumericId {
                    keys.insert(String(numeric))
                }
            }
            var tail: [Song] = []
            for song in diss {
                if keys.contains(song.id) { continue }
                if let numeric = song.qqNumericId,
                   keys.contains(String(numeric)) { continue }
                keys.insert(song.id)
                if let numeric = song.qqNumericId {
                    keys.insert(String(numeric))
                }
                tail.append(song)
            }
            return (tail, tail.isEmpty
                ? "尾补 +0（差集空）" : "尾补 +\(tail.count)")
        }
        if let result = web.result {
            // 网页口直出：已知总数且已满 → 不需尾补（探针仍打）；
            // 未满或总数未知 → 照常差集补尾（差集为空即真满）。
            if let total = web.serverTotal,
               result.songs.count >= total {
                lastQQBaseOrderText = Self.qqOrderTitles(result.songs)
                return (result.songs, result.diagnostic
                    + "；尾补 不需（直出已满 \(total)）")
            }
            let diss = await qqDissForTail(
                session: session, publishedCount: result.songs.count,
                serverTotal: web.serverTotal
            )
            let (tail, note) = tailDifference(
                published: result.songs, diss: diss.songs
            )
            lastQQBaseOrderText = Self.qqOrderTitles(result.songs)
            if tail.isEmpty {
                return (result.songs, result.diagnostic
                    + "；\(note)\(diss.noteSuffix)")
            }
            let final = result.songs + tail
            return (final, "我喜欢成功：\(final.count) 首"
                + "（网页口直出 \(result.songs.count)"
                + "；\(note)\(diss.noteSuffix)"
                + "；网页口：\(web.probe)）")
        }
        // v51 补全第一路：网页口 ID 全集 → CgiGetTrackInfo 按
        // mid 批量补全（安卓 songDetail 实证口，见 V51-NOTES）。
        // 采纳门槛：补全数 ≥ ID 数的 90%。
        if !web.ids.isEmpty {
            let rawCompleted = await qqSongsByMids(web.ids, session: session)
            if rawCompleted.count >= 10,
               rawCompleted.count * 10 >= web.ids.count * 9 {
                // v58（任务二审计）：补全成歌回填网页口条目
                // 时间（补全口是目录数据、本身不带收藏时间）。
                // v61（任务二 a）：同一身份表回填 qqSongType
                // （补全口同样不带收藏关系里的 type）。
                let completed = qqFillSongTypes(
                    Self.qqFillFavoriteTimes(
                        rawCompleted, times: web.times
                    ),
                    types: web.types
                )
                // v56：补全路恒做尾补——另拉一次 DissInfo 做
                // 差集（网页口够不着的最老一批靠它回来），尾
                // 补段恒入诊断。
                // v85：改走 qqDissForTail（首拉空同程重试 +
                // 败因入诊断，见该函数注）。
                let diss = await qqDissForTail(
                    session: session,
                    publishedCount: completed.count,
                    serverTotal: web.serverTotal
                )
                let (tail, note) = tailDifference(
                    published: completed, diss: diss.songs
                )
                lastQQBaseOrderText = Self.qqOrderTitles(completed)
                let final = completed + tail
                return (final, "我喜欢成功：\(final.count) 首"
                    + "（网页口ID补全 \(completed.count)"
                    + "；\(note)\(diss.noteSuffix)"
                    + "；网页口：\(web.probe)）")
            }
        }
        let fallback = await qqLikedSongsViaDiss(session: session)
        if !web.ids.isEmpty, !fallback.songs.isEmpty {
            var byKey: [String: Song] = [:]
            for song in fallback.songs {
                if byKey[song.id] == nil { byKey[song.id] = song }
                if let numeric = song.qqNumericId {
                    let key = String(numeric)
                    if byKey[key] == nil { byKey[key] = song }
                }
            }
            var usedIDs: Set<String> = []
            var ordered: [Song] = []
            for id in web.ids {
                if let song = byKey[id],
                   usedIDs.insert(song.id).inserted {
                    ordered.append(song)
                }
            }
            if ordered.count >= 10,
               ordered.count * 10 >= fallback.songs.count * 9 {
                // v58（任务二审计）：对齐成歌同样回填网页口
                // 条目时间（Diss 侧候选提取已在解析层做过，
                // 这里补网页口身份表的一份）。
                // v61（任务二 a）：qqSongType 同表回填。
                let ordered = qqFillSongTypes(
                    Self.qqFillFavoriteTimes(
                        ordered, times: web.times
                    ),
                    types: web.types
                )
                // v56：对齐路复用已拉的 fallback 做差集尾补，
                // 尾补段恒入诊断。
                let (tail, note) = tailDifference(
                    published: ordered, diss: fallback.songs
                )
                lastQQBaseOrderText = Self.qqOrderTitles(ordered)
                let final = ordered + tail
                return (final, "我喜欢成功：\(final.count) 首"
                    + "（网页口ID对齐 \(ordered.count)；\(note)"
                    + "；网页口：\(web.probe)）")
            }
        }
        var diagnostic = fallback.diagnostic
        if diagnostic.contains("成功") {
            let marker = "（歌单回退 \(fallback.songs.count)）"
            let prefix = "我喜欢成功：已拉 \(fallback.songs.count)"
            if diagnostic.hasPrefix(prefix) {
                diagnostic.insert(
                    contentsOf: marker,
                    at: diagnostic.index(
                        diagnostic.startIndex, offsetBy: prefix.count
                    )
                )
            } else {
                diagnostic += marker
            }
            if !web.probe.isEmpty {
                diagnostic += "；网页口：\(web.probe)"
            }
            // v56：尾补探针恒打——纯回退路没有网页口发布集可
            // 做差集，明写未触发原因，不留空白。
            diagnostic += "；尾补 未触发：网页口无发布集"
        }
        // v64（任务二）：纯回退路整表是 DissInfo 解析的歌，
        // 此前完全不经身份表——出口过一次可信覆盖（表有值
        // 定值、无值保留 Diss 值），与补全/对齐两路同口径。
        let fallbackSongs = qqFillSongTypes(
            fallback.songs, types: web.types
        )
        lastQQBaseOrderText = Self.qqOrderTitles(fallbackSongs)
        return (fallbackSongs, diagnostic)
    }

    /// v51：按 mid 批量补全 QQ 歌曲详情——musicu
    /// music.trackInfo.UniformRuleCtrl / CgiGetTrackInfo，安卓
    /// QqDirectMusicClient.songDetail 实证形状（smali 逐项核
    /// 对，见 V51-NOTES）：param {ctx 0, client 1, mids,
    /// types 全 0, modify_stamp 全 0}，100 一批；响应 data 按
    /// 安卓通用取歌序 [tracks/songs/songlist/list] 找条目数组，
    /// 逐条 Song(from:) / qqFallbackSong 解析、按 mid 建表，
    /// 最后按入参 mid 顺序重排（不依赖服务端返回序）。任一批
    /// 失败即停、返回已补全部分（采纳门槛在分发层把关）。
    private func qqSongsByMids(
        _ mids: [String], session: MusicSession
    ) async -> [Song] {
        guard !mids.isEmpty else { return [] }
        // v58（提速）：先吃跨刷新缓存——账号键变先整份清；
        // 命中的 mid 不再发请求，只补未命中的（槽刷新/手动
        // 刷新里 QQ 段的大头从「全量 1100 首重补」降到「只补
        // 新增/变化的几首」）。缓存回填在波次收尾统一做。
        if qqCompletionCacheKey != session.accountID {
            qqCompletionCache = [:]
            qqCompletionCacheKey = session.accountID
        }
        var byMid: [String: Song] = [:]
        var missing: [String] = []
        var missingSeen: Set<String> = []
        for mid in mids {
            if let cached = qqCompletionCache[mid] {
                byMid[mid] = cached
            } else if missingSeen.insert(mid).inserted {
                missing.append(mid)
            }
        }
        let chunks: [[String]] = stride(
            from: 0, to: missing.count, by: 100
        ).map { Array(missing[$0..<min($0 + 100, missing.count)]) }
        // v57：波次并发（原串行逐批 await，1100 首 ≈ 11 发串行、
        // 是全量路最慢一段）——每波 4 批并行，波内任一批失败
        // （无 data / 无条目数组）则不再开新波、返回已补全部分：
        // 原「任一批失败即停」语义按波粒度保留，采纳门槛仍在
        // 分发层；并发上限 4 有界，不到风控量级。批内解析与
        // 按 mid 建表、最后按入参顺序重排与串行版一致。
        var waveStart = 0
        while waveStart < chunks.count {
            let wave = Array(
                chunks[waveStart..<min(waveStart + 4, chunks.count)]
            )
            let results = await withTaskGroup(
                of: (Int, [String: Song]?).self
            ) { group in
                for (offset, chunk) in wave.enumerated() {
                    group.addTask {
                        let result = await self.qqCGICall(
                            module: "music.trackInfo.UniformRuleCtrl",
                            method: "CgiGetTrackInfo",
                            param: [
                                "ctx": 0, "client": 1,
                                "mids": chunk,
                                "types": [Int](
                                    repeating: 0, count: chunk.count),
                                "modify_stamp": [Int](
                                    repeating: 0, count: chunk.count),
                            ],
                            session: session
                        )
                        guard let data = result.data
                        else { return (offset, nil) }
                        var entries: [[String: Any]]?
                        for key in ["tracks", "songs", "songlist",
                                    "songList", "list"] {
                            if let arr = data[key]
                                as? [[String: Any]] {
                                entries = arr
                                break
                            }
                        }
                        guard let entries else { return (offset, nil) }
                        var local: [String: Song] = [:]
                        for entry in entries {
                            let dict = (entry["song"]
                                as? [String: Any]) ?? entry
                            if let song = Song(from: dict, source: .qq)
                                ?? Self.qqFallbackSong(from: entry) {
                                if local[song.id] == nil {
                                    local[song.id] = song
                                }
                            }
                        }
                        return (offset, local)
                    }
                }
                var collected: [(Int, [String: Song]?)] = []
                for await item in group { collected.append(item) }
                return collected
            }
            var waveFailed = false
            for (_, local) in results.sorted(by: { $0.0 < $1.0 }) {
                guard let local else { waveFailed = true; continue }
                for (mid, song) in local where byMid[mid] == nil {
                    byMid[mid] = song
                }
            }
            if waveFailed { break }
            waveStart += wave.count
        }
        // v58（提速）：本轮新补到的回填跨刷新缓存（按请求 mid
        // 存）；将超上限先整份清再写（有界，见状态声明处）。
        let fetched = missing.filter { byMid[$0] != nil }
        if !fetched.isEmpty {
            if qqCompletionCache.count + fetched.count
                > Self.qqCompletionCacheLimit {
                qqCompletionCache = [:]
            }
            for mid in fetched {
                if let song = byMid[mid] {
                    qqCompletionCache[mid] = song
                }
            }
        }
        return mids.compactMap { byMid[$0] }
    }

    /// v49：QQ 我喜欢网页端强一致源——老 y.qq.com 个人主页的
    /// fav 资产口 fcg_get_profile_order_asset（读资产关系本身，
    /// 不经 DissInfo 的歌单物化；考据见 V49-NOTES）。reqtype
    /// 歌曲档在公开文档里只剩 0/1 两候选，运行时依次探测：
    /// code==0、找到歌曲形条目容器、≥1 条成 Song 才算命中。
    /// result 为 nil 时 probe 带探测摘要，供回退诊断展示。
    private func qqLikedSongsViaWebAsset(
        session: MusicSession
    ) async -> (result: (songs: [Song], diagnostic: String)?,
                ids: [String], probe: String,
                rawCovered: Int, serverTotal: Int?,
                times: [String: Int64], types: [String: Int]) {
        let uin = (session.qqUin ?? session.accountID)
            .filter { $0 >= "0" && $0 <= "9" }
        guard !uin.isEmpty else {
            return (nil, [], "缺 uin，未发请求", 0, nil, [:], [:])
        }
        var probeParts: [String] = []
        var bestIDs: [String] = []
        // v54：与 bestIDs 同档的原始覆盖数 / 服务端总数，
        // 供分发层判短缺、按同序前段做尾补。
        var bestRaw = 0
        var bestTotal: Int?
        // v58：与 bestIDs 同档的收藏时间表（条目身份 → 毫秒），
        // 供分发层给补全/对齐成歌回填 favoriteTime（任务二审计）。
        var bestTimes: [String: Int64] = [:]
        // v61（任务二 a）：与 bestIDs 同档的条目 type 表
        // （条目身份 → songtype），供分发层回填 qqSongType。
        var bestTypes: [String: Int] = [:]
        for reqtype in [0, 1] {
            let attempt = await qqWebAssetAttempt(
                reqtype: reqtype, session: session
            )
            probeParts.append(attempt.probe)
            if attempt.ids.count > bestIDs.count {
                bestIDs = attempt.ids
                bestRaw = attempt.rawCovered
                bestTotal = attempt.serverTotal
                bestTimes = attempt.times
                bestTypes = attempt.types
            }
            if let songs = attempt.songs {
                return ((songs, "我喜欢成功：\(songs.count) 首"
                    + "（网页口 \(songs.count)；\(attempt.probe)）"),
                    attempt.ids, attempt.probe,
                    attempt.rawCovered, attempt.serverTotal,
                    attempt.times, attempt.types)
            }
        }
        return (nil, bestIDs, probeParts.joined(separator: "；"),
                bestRaw, bestTotal, bestTimes, bestTypes)
    }

    /// 网页口单档探测：先单发大窗（sin=0、ein=2000）一口
    /// 吃，吃不完再分页（span 100，sin 按每窗实际返回的原
    /// 始条数步进），窗口上限 40；停点只有收满服务端总数、
    /// 整窗重吐（本窗条目身份全已见）、断网与窗尽。不下去
    /// 重：同歌在「我喜欢」里合法出现两次（v38 实证），保
    /// 持服务端原序原数（重吐窗除外——整窗是旧窗重发，其
    /// 解析歌不并入）。
    /// v53（v52 设备实证：窗 2 整窗重吐停机、只得
    /// 200/1125）：sin/ein 的窗口语义与服务端对不齐（服务
    /// 端可能忽略 sin、或 ein 才是真正的量），不再猜——大
    /// 窗优先、步进按实际返回数、停机只认逐歌新增为 0；
    /// 未拉满已知总数时不整档作废：返回 songs=nil + 全量
    /// ids（含已解析条目的 id），分发层照常走补全/对齐；
    /// 总数未知时维持部分成功口径。
    /// v52：整窗身份比对（解析 Song.id / 提取 ID），删
    /// v51「页首 key 重复即停」的误截断。v51 条目层：容器
    /// 多候选下钻（qqAssetEntries）、条目多候选包裹逐个试
    /// 解析（qqAssetParse）、ID 宽口径提取（qqAssetEntry
    /// ID）；解析不成但提得出 ID 的收进 ids 供补全；解析
    /// 仍 0 时把第一条条目的键名清单写进探针定形。
    private func qqWebAssetAttempt(
        reqtype: Int, session: MusicSession
    ) async -> (songs: [Song]?, ids: [String], probe: String,
                rawCovered: Int, serverTotal: Int?,
                times: [String: Int64], types: [String: Int]) {
        let pageSize = 100
        let bigWindow = 2000
        var collected: [Song] = []
        var ids: [String] = []
        var seenIDs: Set<String> = []
        // v58（任务二审计）：条目身份 → 收藏时间（毫秒）表与
        // 首窗时间类键名探针（见循环内提取处）。
        var times: [String: Int64] = [:]
        // v61（任务二 a）：条目身份 → songtype 表（循环内建，
        // 身份口径与 times 同），分发层回填 qqSongType 用。
        var types: [String: Int] = [:]
        var firstTimeKeys: String?
        var rawTotal = 0
        var idOnlyTotal = 0
        // v54：既解析不成歌、又提不出任何 ID 的条目（v53
        // 设备数 = 原始 1100 − 提出 ID 1000 = 100 条）——
        // 计数 + 第一条顶层键名入探针，判它是什么资产。
        var opaqueCount = 0
        var firstOpaqueKeys: String?
        var serverTotal: Int?
        var seenIdentities: Set<String> = []
        var windowNews: [Int] = []
        var repeatedWindow = false
        var cutShort = false
        var firstEntryKeys: String?
        var sin = 0
        var span = bigWindow
        var windowIndex = 0
        while windowIndex < 40 {
            let request: URLRequest
            do {
                request = try SourceEndpoints.qqFavAssetRequest(
                    reqtype: reqtype, sin: sin,
                    ein: sin + span, session: session
                )
            } catch {
                return (nil, ids, "reqtype=\(reqtype) 请求构造失败",
                        rawTotal, serverTotal, times, types)
            }
            let data: Data
            do {
                data = try await perform(request)
            } catch {
                // v53：断网停机——已拉到的不作废，跳到收尾按
                // 「未拉满走补全 / 总数未知部分成功」处理。
                cutShort = true
                break
            }
            guard let json = try? JSONSerialization.jsonObject(
                with: data
            ) as? [String: Any] else {
                return (nil, ids, "reqtype=\(reqtype) 响应不是 JSON",
                        rawTotal, serverTotal, times, types)
            }
            if let code = json["code"] as? Int, code != 0 {
                return (nil, ids, "reqtype=\(reqtype) code=\(code)",
                        rawTotal, serverTotal, times, types)
            }
            guard let payload = json["data"] as? [String: Any] else {
                return (nil, ids, "reqtype=\(reqtype) 响应缺少 data",
                        rawTotal, serverTotal, times, types)
            }
            guard let pageEntries = Self.qqAssetEntries(in: payload)
            else {
                if windowIndex == 0 {
                    let keys = payload.keys.sorted()
                        .joined(separator: "/")
                    return (nil, ids, "reqtype=\(reqtype) 无歌曲容器"
                        + "（data 键：\(keys)）",
                        rawTotal, serverTotal, times, types)
                }
                break
            }
            if let total = (payload["totalsong"] as? Int)
                ?? (payload["total"] as? Int)
                ?? (payload["totalsongnum"] as? Int)
                ?? (payload["songnum"] as? Int) {
                serverTotal = total
            }
            if windowIndex == 0, let first = pageEntries.first {
                firstEntryKeys = first.keys.sorted()
                    .joined(separator: ",")
                // v58（任务二审计）：首条条目（含候选包裹）里
                // 的时间类键名探针——网页口条目到底带不带收藏
                // 时间字段，下一张设备截图按此定论。
                var timeKeys: [String] = []
                for dict in Self.qqAssetCandidates(first) {
                    for key in dict.keys {
                        let lowered = key.lowercased()
                        if (lowered.contains("time")
                            || lowered.contains("date")
                            || lowered.contains("fav")
                            || lowered.contains("add")
                            || lowered.contains("creat")),
                           !timeKeys.contains(key) {
                            timeKeys.append(key)
                        }
                    }
                }
                if !timeKeys.isEmpty {
                    firstTimeKeys = timeKeys.sorted()
                        .joined(separator: ",")
                }
            }
            windowIndex += 1
            rawTotal += pageEntries.count
            // v53：逐歌身份比对——身份取解析出的 Song.id 或
            // 提取 ID；两者皆无的条目按新增计（不让它触发重
            // 吐误停）。本窗新增为 0 = 服务端在重吐旧窗：本
            // 窗解析歌不并入（全是重发），停机走收尾。
            var windowNew = 0
            var windowSongs: [Song] = []
            for entry in pageEntries {
                var parsed = Self.qqAssetParse(entry)
                let (mid, numeric) = Self.qqAssetEntryID(entry)
                // v58（任务二审计）：收藏时间候选提取——命中
                // 按条目身份建表（分发层给补全/对齐成歌回填
                // favoriteTime），解析直出歌先行回填本条。
                let entryTime = Self.qqEntryFavoriteTime(entry)
                if entryTime != 0 {
                    if let identity = mid ?? numeric ?? parsed?.id,
                       !identity.isEmpty, times[identity] == nil {
                        times[identity] = entryTime
                    }
                    if var song = parsed, song.favoriteTime == nil {
                        song.favoriteTime = entryTime
                        parsed = song
                    }
                }
                // v61（任务二 a）：条目 type 建表（身份口径与
                // times 同）——值取解析成歌自带的 qqSongType
                // （qqAssetParse 已含包裹层 songtype 回填），
                // 歌没解析出来时退包裹层 songtype 原值；分发
                // 层给补全/对齐成歌回填 qqSongType 用。
                let wrapperType = (entry["songtype"] as? Int)
                    ?? (entry["songtype"] as? String)
                        .flatMap { Int($0) }
                if let identity = mid ?? numeric ?? parsed?.id,
                   !identity.isEmpty, types[identity] == nil,
                   let entryType = parsed?.qqSongType
                       ?? wrapperType {
                    types[identity] = entryType
                }
                // ids 收全量（解析成歌的也收）：未拉满时分发
                // 层靠它补全，不再只收仅-id 条目。
                if let anyID = mid ?? numeric ?? parsed?.id,
                   !anyID.isEmpty,
                   seenIDs.insert(anyID).inserted {
                    ids.append(anyID)
                }
                if let song = parsed {
                    windowSongs.append(song)
                    if seenIdentities.insert("s:" + song.id)
                        .inserted {
                        windowNew += 1
                    }
                    continue
                }
                if mid != nil || numeric != nil {
                    idOnlyTotal += 1
                    if let id = mid ?? numeric,
                       seenIdentities.insert("i:" + id).inserted {
                        windowNew += 1
                    }
                } else {
                    // v54：解析不成歌、ID 也提不出——计数并
                    // 留第一条的顶层键名，判它是什么资产。
                    opaqueCount += 1
                    if firstOpaqueKeys == nil {
                        firstOpaqueKeys = entry.keys.sorted()
                            .joined(separator: ",")
                    }
                    windowNew += 1
                }
            }
            windowNews.append(windowNew)
            if windowNew == 0 {
                repeatedWindow = true
                break
            }
            collected.append(contentsOf: windowSongs)
            if let serverTotal, rawTotal >= serverTotal { break }
            // v53：sin 按本窗实际返回的原始条数步进（不按
            // 请求 span），后续窗 span 回落 100。
            sin += pageEntries.count
            span = pageSize
        }
        var probe = "reqtype=\(reqtype) 原始 \(rawTotal)"
            + " 解析 \(collected.count)"
        if idOnlyTotal > 0 { probe += " 仅id \(idOnlyTotal)" }
        if let serverTotal { probe += " 服务端共 \(serverTotal)" }
        // v53：每窗新增摘要（各窗新增身份数，>8 窗截断）。
        var newsText = windowNews.map(String.init)
            .joined(separator: "/")
        if windowNews.count > 8 {
            newsText = windowNews.prefix(8).map(String.init)
                .joined(separator: "/") + "…"
        }
        probe += " 窗 " + (newsText.isEmpty ? "0" : newsText)
        if repeatedWindow { probe += " 重吐" }
        if cutShort { probe += " 断网" }
        // v54：未提 ID 条目（解析不成歌且无 ID）的第一条键
        // 名——判那批条目到底是什么资产（键名截断 30 字）。
        if opaqueCount > 0, let firstOpaqueKeys {
            probe += " 未提\(opaqueCount)首键："
                + String(firstOpaqueKeys.prefix(30))
        }
        // v58（任务二审计）：收藏时间命中数与首窗时间类键名
        // ——QQ 网页口有没有逐曲收藏时间，看这两段定论。
        if !times.isEmpty { probe += " 时戳\(times.count)" }
        if let firstTimeKeys {
            probe += " 时键：" + String(firstTimeKeys.prefix(24))
        }
        // v59（任务五）：首条条目全部顶层键名恒打（截断 160）
        // ——QQ 网页口有没有收藏时间字段，看键名全表定论
        //（v58 只在解析 0 时打 30 字，定不了论）。
        if let firstEntryKeys {
            probe += " 首键："
                + String(firstEntryKeys.prefix(160))
        }
        if collected.isEmpty {
            return (nil, ids, probe, rawTotal, serverTotal, times, types)
        }
        // v53：已知总数未拉满——不整档作废、也不拿截断列
        // 表冒充成功：songs=nil + 全量 ids 交分发层补全。
        if let serverTotal, rawTotal < serverTotal {
            return (nil, ids, probe + " 未拉满",
                    rawTotal, serverTotal, times, types)
        }
        return (collected, ids, probe, rawTotal, serverTotal,
                times, types)
    }

    /// v51：网页口条目容器多候选下钻——已知键先在 data 层
    /// 找、再下钻一层（data.<对象> 内的同名键）；仍无则通用
    /// 扫描取最长的字典数组（data 层及其一层子对象内）。
    private static func qqAssetEntries(
        in payload: [String: Any]
    ) -> [[String: Any]]? {
        let knownKeys = ["songlist", "list", "songs", "songList",
                         "song_list", "tracks", "items", "musiclist"]
        for key in knownKeys {
            if let arr = payload[key] as? [[String: Any]],
               !arr.isEmpty {
                return arr
            }
        }
        for value in payload.values {
            guard let dict = value as? [String: Any] else { continue }
            for key in knownKeys {
                if let arr = dict[key] as? [[String: Any]],
                   !arr.isEmpty {
                    return arr
                }
            }
        }
        var best: [[String: Any]]?
        func consider(_ value: Any) {
            if let arr = value as? [[String: Any]], !arr.isEmpty,
               arr.count > (best?.count ?? 0) {
                best = arr
            }
        }
        for value in payload.values {
            consider(value)
            if let dict = value as? [String: Any] {
                for inner in dict.values { consider(inner) }
            }
        }
        return best
    }

    /// v51：网页口条目的候选包裹（歌曲本体可能直挂条目，也
    /// 可能包在 song/songInfo/songinfo/track/musicData/info/
    /// data 任一层里）。
    private static func qqAssetCandidates(
        _ entry: [String: Any]
    ) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for key in ["song", "songInfo", "songinfo", "track",
                    "musicData", "info", "data"] {
            if let dict = entry[key] as? [String: Any] {
                out.append(dict)
            }
        }
        out.append(entry)
        return out
    }

    /// v51：网页口条目逐候选试解析——每个候选包裹先走
    /// Song(from:) 严形、再走 qqFallbackSong 松散形；最后对
    /// 条目本体再试一次 qqFallbackSong（其自带容器扫描与候
    /// 选表略有出入，互为兜底）。
    private static func qqAssetParse(
        _ entry: [String: Any]
    ) -> Song? {
        var parsed: Song?
        for dict in qqAssetCandidates(entry) {
            if let song = Song(from: dict, source: .qq) {
                parsed = song
                break
            }
            if let song = Self.qqFallbackSong(from: dict) {
                parsed = song
                break
            }
        }
        if parsed == nil {
            parsed = Self.qqFallbackSong(from: entry)
        }
        // v61（任务二 a）：包裹层 songtype 回填——网页口条目
        // 是 {data: 歌曲, songtype: N} 包裹形（v59 首键实
        // 证），歌曲本体与各候选包裹里都没有 "type" 键时，
        // Song 解析留下的 qqSongType 为 nil、写请求只能发
        // songType 0；安卓写路的 songType 取歌 JSON 自身
        // type（恒在位），Del 按 (songId, songType) 匹配既
        // 有记录，type 缺位即 2001 的头号嫌疑。
        // v64（任务二）：定值纪律改口径——包裹 songtype 在
        // 场即定值、覆盖内层解析值（v61 的「内层优先」废
        // 止）。依据 = 15:03 受控实验：《晴天》Add 以
        // type=0 落库（复查已变、总数 +1），其后同步回来
        // 的条目侧值变 1、Del 连试三次空转——收藏记录键
        // 是 (songId, songType) 二元组，记录自带的包裹
        // songtype 才是落库口径，内层目录 type 与 Diss 条
        // 目 type 都不是。包裹缺失时保留内层解析值。
        if var song = parsed {
            if let type = (entry["songtype"] as? Int)
                ?? (entry["songtype"] as? String)
                    .flatMap({ Int($0) }) {
                song.qqSongType = type
                return song
            }
        }
        return parsed
    }

    /// v58（任务二审计）：QQ 条目收藏时间候选提取——标准五键
    /// （Song(from:) / extractFavoriteTime 已查）之外，网页口
    /// 与 DissInfo 条目再试这组「收藏/添加」语义的候选键（逐
    /// 候选包裹）；命中值借 extractFavoriteTime 的合法窗口
    /// 校验把关（秒/毫秒自适应、[2000-01-01, 明天]）。刻意
    /// 不收 create_time 类键：曲目对象自带的创建时间不是用户
    /// 收藏时间，误收会把全列表的排序污染成发布时间序。
    /// 返回毫秒，0 = 无（QQ 到底有没有逐曲收藏时间，以设备
    /// 探针「时键：/时戳N」为准，本函数只负责有则取）。
    private static let qqTimeCandidateKeys = [
        "collect_time", "collect_timestamp", "collected_at",
        "added_at", "added_timestamp", "fav_time", "favtime",
        "add_time", "addtime", "collecttime",
    ]

    private static func qqEntryFavoriteTime(
        _ entry: [String: Any]
    ) -> Int64 {
        for dict in qqAssetCandidates(entry) {
            for key in qqTimeCandidateKeys {
                guard let raw = dict[key] else { continue }
                let time = Song.extractFavoriteTime(
                    from: [["collect_time": raw]]
                )
                if time != 0 { return time }
            }
        }
        // v59（任务五）：全表语义扫描——候选键表之外，任何键
        // 名含 time/date/collect/add/fav 的字段也试提取（命中
        // 值同样过合法窗口校验）；刻意排除含 creat 的键（曲
        // 目创建时间不是用户收藏时间，同 v58 口径）。网页口
        // 与 DissInfo 两路共用本函数，一并覆盖。
        for dict in qqAssetCandidates(entry) {
            for key in dict.keys {
                let lowered = key.lowercased()
                guard lowered.contains("time")
                    || lowered.contains("date")
                    || lowered.contains("collect")
                    || lowered.contains("add")
                    || lowered.contains("fav"),
                      !lowered.contains("creat"),
                      !qqTimeCandidateKeys.contains(key),
                      let raw = dict[key]
                else { continue }
                let time = Song.extractFavoriteTime(
                    from: [["collect_time": raw]]
                )
                if time != 0 { return time }
            }
        }
        return 0
    }

    /// v58（任务二审计）：按身份表回填收藏时间——身份口径与
    /// 网页口建表一致（Song.id 或数字 id 字符串）；已有时间
    /// 的不覆盖。
    private static func qqFillFavoriteTimes(
        _ songs: [Song], times: [String: Int64]
    ) -> [Song] {
        guard !times.isEmpty else { return songs }
        return songs.map { song in
            guard song.favoriteTime == nil else { return song }
            var filled = song
            if let time = times[song.id] {
                filled.favoriteTime = time
            } else if let numeric = song.qqNumericId,
                      let time = times[String(numeric)] {
                filled.favoriteTime = time
            }
            return filled
        }
    }

    /// v61（任务一）：序检标题串——前 5 首标题各截 6 字、
    /// 逗号连接（网 / D / 发三处共用同一口径）。
    static func qqOrderTitles(_ songs: [Song]) -> String {
        songs.prefix(5)
            .map { String($0.title.prefix(6)) }
            .joined(separator: ",")
    }

    /// v61（任务二 a）：按身份表回填 qqSongType——身份口径
    /// 与 qqFillFavoriteTimes 同（Song.id 或数字 id 字符
    /// 串）。
    /// v64（任务二）：回填改「可信覆盖」——身份表（来源 =
    /// 网页口包裹 songtype，qqAssetParse 定值）有值即定
    /// 值，覆盖歌曲现值：发布集多条路（差集尾补 / ID 对
    /// 齐 / 纯回退）的 Song 本体来自 DissInfo 解析，其
    /// type 与落库口径不一致（晴天 Diss 侧 1、落库 0，
    /// 15:03 受控实验），v61 的「只填空」让 Diss 值先到
    /// 先得、可信值永远赢不了。身份表无值时保留现值
    /// （DissInfo 只填空、不作废）。补全缓存里同 mid 条
    /// 目同步定值（缓存回读的歌同样带可信 type 进写
    /// 路），不再只填空。
    private func qqFillSongTypes(
        _ songs: [Song], types: [String: Int]
    ) -> [Song] {
        guard !types.isEmpty else { return songs }
        return songs.map { song in
            let trusted = types[song.id]
                ?? song.qqNumericId.flatMap { types[String($0)] }
            guard let trusted else { return song }
            var filled = song
            filled.qqSongType = trusted
            if var cached = qqCompletionCache[song.id],
               cached.qqSongType != trusted {
                cached.qqSongType = trusted
                qqCompletionCache[song.id] = cached
            }
            return filled
        }
    }

    /// v51：网页口条目 ID 宽口径提取——跨全部候选包裹找：
    /// mid 键 [qq_mid/mid/songmid/songMid/song_mid/track_mid/
    /// musicMid]（非空字符串）、数字键 [songid/songId/songID/
    /// musicid/musicId/id]（Int 或纯数字字符串）。资产口其他
    /// 资产类型（歌单/专辑/歌手）的条目提不出歌曲 ID，靠这
    /// 一关与歌曲形区分。
    private static func qqAssetEntryID(
        _ entry: [String: Any]
    ) -> (mid: String?, numeric: String?) {
        let midKeys = ["qq_mid", "mid", "songmid", "songMid",
                       "song_mid", "track_mid", "musicMid"]
        let numKeys = ["songid", "songId", "songID",
                       "musicid", "musicId", "id"]
        let candidates = qqAssetCandidates(entry)
        for dict in candidates {
            for key in midKeys {
                if let value = dict[key] as? String,
                   !value.isEmpty {
                    return (value, nil)
                }
            }
        }
        for dict in candidates {
            for key in numKeys {
                if let value = dict[key] as? Int {
                    return (nil, String(value))
                }
                if let value = dict[key] as? String,
                   Int64(value) != nil {
                    return (nil, value)
                }
            }
        }
        return (nil, nil)
    }

    /// v58（提速）：DissInfo 全量列表 60 秒短缓存外壳——同
    /// 账号 60 秒内的重复调用（qqLikedSongs 一程内的差集尾
    /// 补/对齐/回退，及跨刷新的槽刷新/手动刷新）直接回缓存
    /// 份，不重拉 11 页；只缓存非空结果（空结果多半是失败，
    /// 不钉住）。新鲜度口径见 V58-NOTES。
    private func qqLikedSongsViaDiss(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        // v59（任务四）：手动强制刷新绑定期禁读缓存——交集
        // 裁剪的基准必须是本程现拉（拉完照常回写缓存）。
        if !Self.forceFreshDiss, let cache = qqDissCache,
           cache.accountID == session.accountID,
           !cache.songs.isEmpty,
           Date().timeIntervalSince(cache.fetchedAt)
               < Self.qqDissCacheTTL {
            return (cache.songs, cache.diagnostic)
        }
        let fresh = await qqLikedSongsViaDissFresh(session: session)
        if !fresh.songs.isEmpty {
            qqDissCache = (
                accountID: session.accountID, fetchedAt: Date(),
                songs: fresh.songs, diagnostic: fresh.diagnostic
            )
        }
        return fresh
    }

    /// v86：DissInfo 用的 encryptUin 解析——会话直存优先，
    /// 其次按账号保险库（键 = session.qqUin ?? accountID，
    /// 归一数字）。fromVault 供诊断标注来源、区分状态。
    private func qqDissEncryptUin(
        session: MusicSession
    ) -> (value: String?, fromVault: Bool) {
        if let enc = session.qqEncryptUin, !enc.isEmpty {
            return (enc, false)
        }
        let key = session.qqUin ?? session.accountID
        if let enc = QQEncryptUinVault.encryptUin(forUin: key) {
            return (enc, true)
        }
        return (nil, false)
    }

    /// 我喜欢歌单路（v49 起为回退）：DissInfo 的固定目录
    /// dirid=201 就是“我喜欢”，disstid=0；enc_host_uin 必须
    /// 带 encryptUin，缺失时按安卓同款文案报错，不发注定
    /// 失败的请求。
    /// v23（工作流 C）：分页拉全——安卓 QqMusicRepository.likedSongs 以
    /// offset/limit=100 分页、读第一页的 total（DissInfo data.total_song_num）
    /// 直到收满，最多 100 页。v21 只拉第一页 100 首，真机上用户歌单超过
    /// 100 首时永远只显示 99 首。
    /// v86：拆为解析层（本函数）+ qqDissFetch 本体——enc
    /// 来源改「会话直存 ‖ 保险库回填」；两者均无时不带 enc
    /// 直拉一次作备路（与 qqDissSongs 既有口径同），成功
    /// 即用，再败才回缺失文案，且文案标明「保险库也无」，
    /// 尾补诊断（40 字截断）内即可区分两态。
    private func qqLikedSongsViaDissFresh(
        session: MusicSession
    ) async -> (songs: [Song], diagnostic: String) {
        let resolved = qqDissEncryptUin(session: session)
        if let enc = resolved.value {
            let result = await qqDissFetch(
                session: session, encryptUin: enc)
            if resolved.fromVault, !result.songs.isEmpty {
                return (result.songs,
                        result.diagnostic + "（保险库回填）")
            }
            return result
        }
        let bare = await qqDissFetch(
            session: session, encryptUin: nil)
        if !bare.songs.isEmpty {
            return (bare.songs, bare.diagnostic + "（无enc直拉）")
        }
        return ([], "我喜欢失败：会话缺少加密账号标识（encryptUin·保险库也无），请退出 QQ 后重新扫码登录")
    }

    /// DissInfo 我喜欢分页拉全本体（v86 前的
    /// qqLikedSongsViaDissFresh 函数体逐字）：encryptUin
    /// 有值才带 enc_host_uin，nil 即裸拉（v86 备路专用）。
    private func qqDissFetch(
        session: MusicSession, encryptUin: String?
    ) async -> (songs: [Song], diagnostic: String) {
        let pageSize = 100
        var collected: [Song] = []
        var total: Int?
        var rawCollected = 0
        // v40（ITEM Q2）：阶段计数——解析总数（成 Song 后、裁剪前）
        // 与裁剪总数，与原始条数三段对账，定位丢失发生在哪一段。
        var parsedTotal = 0
        var trimmedTotal = 0
        var begin = 0
        // v38（ITEM R2）：去重口径推翻 v25 的裸 song.id 去重——同一
        // songmid 在「我喜欢」里真实出现两次的条目会被吃掉（验收
        // 数：原 App 1126 首，旧代码拉 1124 = 原始 1126 条被吃 2；
        // 服务端 total_song_num 自报 1125 只是个计数器、与列表实际
        // 条数可差 1，不作准）。
        // v39（ITEM S2）：v38 的单条接缝规则仍误吃 1——同一首歌在
        // 原列表里相邻出现两次、分页边界正好落在两条之间时，下一
        // 页首条与上一页末条全同键，被判「接缝重现」丢弃（设备
        // 实数差恰为 1，与此吻合）。改为成段重叠裁剪：新页的全同
        // 键序列与已拉尾部按最长连续对齐求重叠 k，只在 k ≥ 2 时
        // 裁掉前 k 条（单条巧合 k=1 不裁——那正是相邻两条同歌被
        // 边界劈开的形状）；整页都落在已拉尾部内（k == 本页条数）
        // 判服务端重复吐页，整页丢弃并停，防死循环灌数。
        var collectedKeys: [String] = []
        func fullKey(_ song: Song) -> String {
            "\(song.id)|\(song.favoriteTime ?? -1)|\(song.title)"
        }
        for _ in 0..<100 {
            var param: [String: Any] = [
                "disstid": 0, "dirid": 201, "tag": true,
                "song_begin": begin, "song_num": pageSize,
                "userinfo": true, "orderlist": true, "onlysonglist": true,
            ]
            if let encryptUin {
                param["enc_host_uin"] = encryptUin
            }
            let result = await qqCGICall(
                module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
                param: param,
                session: session
            )
            guard let data = result.data else {
                // v59：本程 Diss 没拉齐——交集裁剪基准作废
                //（complete=false），别让上一程的完整快照冒充
                // 本程基准（外壳另有 15 秒新鲜度闸，此为双保险）。
                lastDissSet = (ids: [], total: nil, complete: false,
                               fetchedAt: Date())
                if collected.isEmpty {
                    return ([], "我喜欢失败：\(result.failure ?? "未知原因")")
                }
                return (collected, "我喜欢部分成功：已拉 \(collected.count) 首，"
                    + "第 \(begin / pageSize + 1) 页失败（\(result.failure ?? "未知原因")）"
                    + "（原始 \(rawCollected) 条，解析 \(parsedTotal) 首，"
                    + "裁剪 \(trimmedTotal) 首）")
            }
            // total 每页都读、取最新（第一页的计数可能已过期）；
            // 只作诊断展示与「响应完全没给 hasmore 时」的兜底收尾，
            // 不再按它提前截断（见上 v38 注）。
            if let pageTotal = (data["total_song_num"] as? Int)
                ?? (data["songlist_size"] as? Int)
                ?? (data["total"] as? Int)
                ?? (data["songnum"] as? Int) {
                total = pageTotal
            }
            // v25（审计 D）：song_begin 按页号 ×100 递增（区间偏移
            // 语义，与安卓一致，不按实收递增）；续页看服务端
            // hasmore，不拿解析后条数比页长。
            let rawCount = (data["songlist"] as? [[String: Any]])?.count ?? 0
            // v59（任务五）：第一页第一条条目的顶层键名留存
            //（外壳拼进诊断，与网页口首键对照定论时间字段）。
            if begin == 0,
               let firstEntry = (data["songlist"]
                   as? [[String: Any]])?.first {
                lastDissFirstKeys = firstEntry.keys.sorted()
                    .joined(separator: ",")
            }
            let page = Self.qqSongs(fromDissData: data)
            parsedTotal += page.count
            // v39（ITEM S2）：成段重叠裁剪——最长连续对齐的重叠 k。
            let pageKeys = page.map { fullKey($0) }
            var overlap = 0
            let maxOverlap = min(pageKeys.count, collectedKeys.count)
            if maxOverlap > 0 {
                for k in stride(from: maxOverlap, through: 1, by: -1) {
                    if Array(pageKeys.prefix(k)) == Array(collectedKeys.suffix(k)) {
                        overlap = k
                        break
                    }
                }
            }
            if pageKeys.count >= 2, overlap == pageKeys.count {
                // 整页都已在已拉尾部里：服务端重复吐页，停。
                // （只认 ≥2 条：1 条的尾页恰与尾部同键是相邻同歌被
                // 边界劈开的合法形状，不能当重复页丢。）
                break
            }
            let accepted = overlap >= 2
                ? Array(page.dropFirst(overlap)) : page
            trimmedTotal += page.count - accepted.count
            collected.append(contentsOf: accepted)
            collectedKeys.append(contentsOf: accepted.map { fullKey($0) })
            rawCollected += rawCount
            begin += pageSize
            let hasMoreFlag = (data["hasmore"] as? Bool)
                ?? (data["hasmore"] as? Int).map { $0 == 1 }
            if let hasMoreFlag {
                if !hasMoreFlag { break }
            } else if let total, rawCollected >= total {
                break
            }
            if rawCount == 0 { break }
        }
        // v39（ITEM S2）：诊断以「已拉 N（原始 R 条）」领起，用户
        // 截图即可对账（N 应等于原 App 实数；R 为服务端原始条目数，
        // 两者差 = 成段重叠裁剪数 + 解析丢弃数）；服务端 total 只作旁证。
        // v40（ITEM Q2）：扩为三段计数——原始 R（分页收集）→ 解析 P
        //（成 Song、裁剪前）→ 裁剪 T，出口 N = P − T；第三段
        //「分区 S 首」由 homeFeed 组装后追加到本条诊断。
        // v59（任务四）：交集裁剪基准快照——complete 只认实拉
        // 条数与服务端自报 total 恰好相等（v38 注：计数器可与
        // 实数差 1，差 1 即判未拉齐、不裁，宁漏裁不误裁）。
        var dissIDs = Set(collected.map { $0.id })
        for song in collected {
            if let numeric = song.qqNumericId {
                dissIDs.insert(String(numeric))
            }
        }
        lastDissSet = (
            ids: dissIDs, total: total,
            complete: total != nil && collected.count == total,
            fetchedAt: Date()
        )
        if let total {
            return (collected, "我喜欢成功：已拉 \(collected.count)"
                + "（原始 \(rawCollected) 条，解析 \(parsedTotal) 首，"
                + "裁剪 \(trimmedTotal) 首，服务端共 \(total) 首）")
        }
        return (collected, "我喜欢成功：已拉 \(collected.count)"
            + "（原始 \(rawCollected) 条，解析 \(parsedTotal) 首，"
            + "裁剪 \(trimmedTotal) 首）")
    }

    /// 拉一个普通歌单（DissInfo CgiGetDiss，disstid 为歌单号）。
    /// 参数形状与 likedSongs 相同；encryptUin 有就带（每日歌单在旧会话上
    /// 没有 encryptUin 时也先试一次不带的）。
    private func qqDissSongs(
        disstid: String, session: MusicSession, limit: Int
    ) async -> (songs: [Song]?, failure: String?) {
        var param: [String: Any] = [
            "disstid": Int(disstid) ?? 0, "tag": true,
            "song_begin": 0, "song_num": limit,
            "userinfo": true, "orderlist": true, "onlysonglist": true,
        ]
        if let encryptUin = session.qqEncryptUin, !encryptUin.isEmpty {
            param["enc_host_uin"] = encryptUin
        }
        let result = await qqCGICall(
            module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
            param: param, session: session
        )
        guard let data = result.data else { return (nil, result.failure) }
        return (Self.qqSongs(fromDissData: data), nil)
    }

    /// v62（任务一）：QQ 写路专用调用（安卓 cgiAndroidWrite
    /// 形状，请求构造见 SourceEndpoints.qqAndroidWriteRequest；
    /// 仅 setFavorite 的 Add/Del 用，读路 qqCGICall 不动）。
    /// 回包解析与 qqCGICall 同口径：取 req_0（写路顶层键，
    /// 退 <module>.<method>）→ 其 code/ret 非 0 判失败
    /// （failure 带「服务端 code=」）→ 返回其 data，模块级
    /// retCode/code 由调用方（写判据）判读。
    private func qqAndroidWriteCall(
        module: String, method: String, param: [String: Any],
        session: MusicSession
    ) async -> (data: [String: Any]?, failure: String?) {
        let request: URLRequest
        do {
            request = try SourceEndpoints.qqAndroidWriteRequest(
                module: module, method: method, param: param,
                session: session
            )
        } catch {
            return (nil, "请求构造失败")
        }
        let data: Data
        do {
            data = try await perform(request)
        } catch let error as SourceError {
            return (nil, error.errorDescription ?? "请求失败")
        } catch {
            return (nil, error.localizedDescription)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any] else {
            return (nil, "响应不是 JSON")
        }
        let key = "\(module).\(method)"
        let req = (json["req_0"] as? [String: Any])
            ?? (json[key] as? [String: Any])
        guard let req else {
            let topCode = (json["code"] as? Int)
                .map { "（顶层 code=\($0)）" } ?? ""
            return (nil, "响应缺少 req_0\(topCode)")
        }
        let code = (req["code"] as? Int) ?? (req["ret"] as? Int)
        if let code, code != 0 {
            return (nil, "服务端 code=\(code)")
        }
        guard let reqData = req["data"] as? [String: Any] else {
            return (nil, "响应缺少 data")
        }
        return (reqData, nil)
    }

    /// 一次安卓 cgi 语义的调用：返回 req 对象的 data；失败时 failure 带
    /// 服务端 code 或具体原因（进诊断行，不吞）。
    private func qqCGICall(
        module: String, method: String, param: [String: Any], session: MusicSession
    ) async -> (data: [String: Any]?, failure: String?) {
        let request: URLRequest
        do {
            request = try SourceEndpoints.qqCGIRequest(
                module: module, method: method, param: param, session: session
            )
        } catch {
            return (nil, "请求构造失败")
        }
        let data: Data
        do {
            data = try await perform(request)
        } catch let error as SourceError {
            return (nil, error.errorDescription ?? "请求失败")
        } catch {
            return (nil, error.localizedDescription)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "响应不是 JSON")
        }
        let key = "\(module).\(method)"
        let req = (json[key] as? [String: Any]) ?? (json["req_0"] as? [String: Any])
        guard let req else {
            let topCode = (json["code"] as? Int).map { "（顶层 code=\($0)）" } ?? ""
            return (nil, "响应缺少 \(key)\(topCode)")
        }
        let code = (req["code"] as? Int) ?? (req["ret"] as? Int)
        if let code, code != 0 {
            return (nil, "服务端 code=\(code)")
        }
        guard let reqData = req["data"] as? [String: Any] else {
            return (nil, "响应缺少 data")
        }
        return (reqData, nil)
    }

    /// DissInfo 响应 data.songlist → [Song]（条目可能是裸歌曲对象，
    /// 也可能包了一层 "song"，两种都认）。
    /// v28：收藏时间先在 Song(from:) 内层提取；内层没有时再看外层
    /// 条目（安卓 QqMusicParsing 传 values=[条目, 内层 song] 同款）。
    private static func qqSongs(fromDissData data: [String: Any]) -> [Song] {
        let list = data["songlist"] as? [[String: Any]] ?? []
        return list.compactMap { entry in
            let dict = (entry["song"] as? [String: Any]) ?? entry
            if var song = Song(from: dict, source: .qq) {
                if song.favoriteTime == nil {
                    let outer = Song.extractFavoriteTime(from: [entry])
                    if outer != 0 { song.favoriteTime = outer }
                }
                // v58（任务二审计）：标准五键之外再试候选键
                // 表（Diss 条目预期多半无时间，如实取舍）。
                if song.favoriteTime == nil {
                    let candidate = Self.qqEntryFavoriteTime(entry)
                    if candidate != 0 { song.favoriteTime = candidate }
                }
                return song
            }
            // v40（ITEM Q2）：字段不全被 Song(from:) 判 nil 的条目
            // 走兜底成行，不再整首静默丢弃（见 qqFallbackSong）。
            return Self.qqFallbackSong(from: entry)
        }
    }

    /// v40（ITEM Q2）：DissInfo 条目的兜底成行。Song(from:) 有两道
    /// 硬门（id 解析不出 / 标题为空即判 nil），且标题只查传入 dict
    /// 的顶层，而 id 查 track/song/songInfo 四个容器——条目被
    /// songInfo 等异形包裹、或内层缺标题键时，id 能过、标题在
    /// 顶层找不到，整首被丢（v39 设备账：原始 1126 → 出口 1125，
    /// 裁剪只减 ≥2 对不上，解析丢弃恰 1 是唯一吻合的解释）。
    /// 兜底口径：容器链里有 mid 用 mid、有数字 id/songid 用数字
    /// id，两样都没有才真丢弃；标题查各容器、仍缺用占位
    /// 「未知歌曲」；歌手/数字 id/type/mediaMid/收藏时间尽力带上
    /// （收藏写接口与合并排序要用）。仅 DissInfo 路用，搜索路
    /// 的严格解析不动。
    private static func qqFallbackSong(from entry: [String: Any]) -> Song? {
        let containers: [[String: Any]] = [
            entry["song"] as? [String: Any],
            entry["songInfo"] as? [String: Any],
            entry["track"] as? [String: Any],
            entry,
        ].compactMap { $0 }
        var mid: String?
        midSearch: for key in ["qq_mid", "mid", "songmid",
                               "song_mid", "track_mid"] {
            for container in containers {
                if let value = container[key] as? String, !value.isEmpty {
                    mid = value
                    break midSearch
                }
            }
        }
        var numericID: Int64?
        for container in containers {
            if let value = container["id"] as? Int {
                numericID = Int64(value); break
            }
            if let value = container["songid"] as? Int {
                numericID = Int64(value); break
            }
            if let value = container["id"] as? String,
               let number = Int64(value) {
                numericID = number; break
            }
            if let value = container["songid"] as? String,
               let number = Int64(value) {
                numericID = number; break
            }
        }
        guard let id = mid ?? numericID.map(String.init) else { return nil }
        var title = ""
        for container in containers {
            if let value = (container["songname"] as? String)
                ?? (container["name"] as? String)
                ?? (container["title"] as? String), !value.isEmpty {
                title = value
                break
            }
        }
        if title.isEmpty { title = "未知歌曲" }
        var artist = ""
        for container in containers {
            if let value = container["singer"] as? String {
                artist = value
                break
            }
            if let singers = container["singer"] as? [[String: Any]] {
                let joined = singers
                    .compactMap { $0["name"] as? String }
                    .joined(separator: " / ")
                if !joined.isEmpty { artist = joined; break }
            }
        }
        var songType: Int?
        for container in containers {
            if let value = container["type"] as? Int {
                songType = value
                break
            }
        }
        var fileDict: [String: Any]?
        for container in containers {
            if let file = container["file"] as? [String: Any] {
                fileDict = file
                break
            }
        }
        let mediaMid = (fileDict?["media_mid"] as? String)
            ?? (fileDict?["strMediaMid"] as? String)
            ?? (entry["media_mid"] as? String)
            ?? (entry["strMediaMid"] as? String)
        let favoriteTime = Song.extractFavoriteTime(
            from: containers + [entry]
        )
        return Song(
            id: id, title: title, artist: artist, album: nil,
            source: .qq, duration: 0, coverURL: nil,
            mediaMid: mediaMid,
            qqNumericId: numericID, qqSongType: songType,
            favoriteTime: favoriteTime == 0 ? nil : favoriteTime
        )
    }

    /// 从 RecommendFeed 的 data 里找每日歌单卡的 dissid（安卓 findDailyCard +
    /// identifier(id/tid/dissid) 的镜像）：遍历 v_shelf → v_niche → v_card，
    /// 先挑标题含「每日」/subtype 含 daily 的卡，再退到第一张有合法歌单号的卡。
    /// 合法歌单号 = 匹配 ^[1-9][0-9]{0,19}$。
    private static func qqDailyDissID(from feedData: [String: Any]) -> String? {
        var cards: [[String: Any]] = []
        func collectCards(from dict: [String: Any]) {
            if let arr = dict["v_card"] as? [[String: Any]] {
                cards.append(contentsOf: arr)
            }
            if let shelves = dict["v_shelf"] as? [[String: Any]] {
                for shelf in shelves {
                    if let niches = shelf["v_niche"] as? [[String: Any]] {
                        for niche in niches { collectCards(from: niche) }
                    }
                    collectCards(from: shelf)
                }
            }
        }
        collectCards(from: feedData)
        func dissID(of card: [String: Any]) -> String? {
            for key in ["id", "tid", "dissid"] {
                if let value = card[key] as? String, Self.isNumericDissID(value) { return value }
                if let value = card[key] as? Int, value > 0 { return String(value) }
            }
            return nil
        }
        for card in cards {
            let title = (card["title"] as? String) ?? ""
            let subtype = (card["subtype"] as? String) ?? ""
            if title.contains("每日") || subtype.lowercased().contains("daily"),
               let id = dissID(of: card) {
                return id
            }
        }
        for card in cards {
            if let id = dissID(of: card) { return id }
        }
        return nil
    }

    private static func isNumericDissID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 20,
              let first = value.first, first >= "1", first <= "9" else { return false }
        return value.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    // MARK: - 传输

    private func perform(_ request: URLRequest) async throws -> Data {
        // v34（ITEM 3）：统一给 perform 的请求封顶 20 秒超时
        // （QQ 搜索/歌词/取址同路），不许任何一路无限挂住。
        var request = request
        if request.timeoutInterval > 20 || request.timeoutInterval == 0 {
            request.timeoutInterval = 20
        }
        // v46：三喜欢槽取数期间（TaskLocal 绑定期）不走任何
        // 缓存——本地与远端缓存一概忽略，必达源站（见
        // bypassResponseCache 注释）。
        if Self.bypassResponseCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SourceError.network(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.invalidResponse
        }
        switch http.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            // 对标安卓 call 里的 Unauthorized / 会话刷新失败（null message）。
            throw SourceError.unauthorized
        case 404:
            throw SourceError.notFound
        default:
            throw SourceError.httpStatus(http.statusCode)
        }
    }
}

/// 各音源的请求构造（路径 + 参数 + 请求头），集中在一处，方便联调时一次性改对。
enum SourceEndpoints {

    /// 搜索请求。路径已核实（v2 实测）：
    /// QQ 走 c.y.qq.com/soso/fcgi-bin/client_search_cp；网易走中继 ncm/cloudsearch。
    static func searchRequest(
        keyword: String, source: MusicSource, config: SourceConfiguration
    ) throws -> URLRequest {
        switch source {
        case .qq:
            return try get(
                base: config.qqBaseURL, path: "soso/fcgi-bin/client_search_cp",
                query: ["w": keyword, "format": "json", "n": "20", "p": "1"],
                session: nil
            )
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/cloudsearch",
                query: ["keywords": keyword, "type": "1", "limit": "20"],
                session: nil
            )
        case .kugou:
            // 酷狗搜索走 KugouClient 直连，本路不达（仅为穷举完整）。
            throw SourceError.notConfigured("酷狗搜索走 KugouClient 直连")
        case .qishui:
            throw SourceError.notConfigured("汽水搜索走 SodaClient 直连")
        case .kugouLite:
            throw SourceError.notConfigured("概念版搜索走 KugouLiteClient 直连")
        case .migu:
            throw SourceError.notConfigured("咪咕搜索走 MiguClient 直连")
        }
    }

    /// v113：QQ 搜索单页请求（searchAll 翻页用）——与
    /// searchRequest 的 QQ 分支同形状，只 p 页码可变。
    static func qqSearchRequest(
        keyword: String, page: Int, config: SourceConfiguration
    ) throws -> URLRequest {
        try get(
            base: config.qqBaseURL, path: "soso/fcgi-bin/client_search_cp",
            query: ["w": keyword, "format": "json",
                    "n": "20", "p": String(page)],
            session: nil
        )
    }

    /// 取播放地址请求。
    /// QQ：安卓侧走 `https://u.y.qq.com/cgi-bin/musicu.fcg`（`music.vkey.GetVkey`/`UrlGetVkey`），
    /// v2 实测：匿名请求返回 code 0 但 purl 为空、带 filename 时 10006——QQ 播歌大概率要登录态，
    /// 这里按 smali 原样构造（含登录后的 uin/Cookie），登录前走解析回退链，真机登录后验证。
    /// 网易：中继 `ncm/song/url`，实测未登录返回“未登录”，必须带登录 Cookie。
    static func resolveRequest(
        song: Song,
        quality: AudioQuality,
        allowDolby: Bool,
        session: MusicSession?,
        config: SourceConfiguration
    ) throws -> URLRequest {
        switch song.source {
        case .qq:
            return try qqResolveRequest(
                song: song, quality: quality, session: session
            )
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/song/url",
                query: [
                    "id": song.id,
                    "level": quality.rawValue,
                ],
                session: session
            )
        case .kugou:
            // 酷狗取址走 KugouClient 直连，本路不达（仅为穷举完整）。
            throw SourceError.notConfigured("酷狗取址走 KugouClient 直连")
        case .qishui:
            throw SourceError.notConfigured("汽水取址走 SodaClient 直连")
        case .kugouLite:
            throw SourceError.notConfigured("概念版取址走 KugouLiteClient 直连")
        case .migu:
            throw SourceError.notConfigured("咪咕取址走 MiguClient 直连")
        }
    }

    /// QQ 取播放地址：musicu.fcg POST（v22 改安卓 QqDirectMusicClient.songUrl 原样）。
    /// v21 及之前是网页版拼凑形状：键名 req_0、filename 传字符串、URL 带
    /// g_tk=5381、comm 用 QQDevice.comm（ct=24/cv="0"/platform=yqq.json）且没有
    /// authst——服务端按匿名处理，返回 code=0 但 purl 为空（v2 实测匿名即此
    /// 表现），真机上就是播不了。安卓形状（smali 核实）：
    /// - body 键名 "music.vkey.GetVkey.UrlGetVkey"，裸 URL 无 query；
    /// - param：uin / filename（单元素数组）/ guid / songmid / songtype / ctx；
    /// - comm = 带凭证 common + songUrl 专用 override（见 qqVkeyComm）；
    /// - UA "QQMusic 14090008(android 15)"。
    /// filename = prefix + songmid + mediaMid + "." + ext（QqMusicStreamQuality.filename
    /// 不变）；档位取 AVPlayer 可播子集（安卓含 ogg 候选，iOS 播不了 ogg）：
    /// standard → M500(.mp3)，exhigh/auto → M800(.mp3)，dolby → C400(.m4a)。
    static func qqResolveRequest(
        song: Song, quality: AudioQuality, session: MusicSession?
    ) throws -> URLRequest {
        let (prefix, ext): (String, String) = {
            switch quality {
            case .exhigh, .auto: return ("M800", "mp3")
            case .dolby: return ("C400", "m4a")
            default: return ("M500", "mp3")
            }
        }()
        let mediaMid = song.mediaMid ?? song.id
        let filename = "\(prefix)\(song.id)\(mediaMid).\(ext)"
        return try qqResolveRequest(song: song, filename: filename, session: session)
    }

    /// v23（工作流 A）：按指定 filename 构造一次 UrlGetVkey 请求——候选
    /// 循环在 DefaultMusicSourceAPI.qqResolve 里逐个调用本方法。
    static func qqResolveRequest(
        song: Song, filename: String, session: MusicSession?
    ) throws -> URLRequest {
        // v24：uin 优先登录落点直存字段 qqUin，退回 accountID。
        let uin = session?.qqUin ?? session?.accountID ?? "0"
        let body: [String: Any] = [
            "comm": qqVkeyComm(session: session),
            "music.vkey.GetVkey.UrlGetVkey": [
                "module": "music.vkey.GetVkey",
                "method": "UrlGetVkey",
                "param": [
                    "uin": uin,
                    "filename": [filename],
                    "guid": QQDevice.randomGUID(),
                    "songmid": [song.id],
                    "songtype": [0],
                    "ctx": 0,
                ] as [String: Any],
            ] as [String: Any],
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw SourceError.notConfigured("无法构造 QQ 播放地址请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("QQMusic 14090008(android 15)", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let credential = session?.credential, !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// v22：songUrl 专用 comm（安卓 common(credential) + songUrl override，smali 核实）。
    /// 基础 comm 与用户数据同款（有会话时带 qq/authst/tmeLoginType——缺 authst 会被
    /// 当匿名、purl 为空），再覆盖 cv/v=14090008、chid、QIMEI=""、OpenUDID 系列、
    /// aid 与机型字段（安卓 .line 875–888 的 override 对象逐项对齐）。
    static func qqVkeyComm(session: MusicSession?) -> [String: Any] {
        var comm: [String: Any]
        if let session {
            // v24：authst 只从直存字段 session.qqMusicKey 构造（见
            // qqUserDataComm(session:musicKey:) 注释）；字段为空即不带
            // authst，播放诊断会明示「authst缺失」，不再静默匿名化。
            comm = qqUserDataComm(session: session, musicKey: session.qqMusicKey)
        } else {
            comm = [
                "ct": 11, "cv": 7658, "v": 7658,
                "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
                "tmeAppID": "qqmusic", "format": "json",
                "inCharset": "utf-8", "outCharset": "utf-8", "uid": "0",
            ]
        }
        comm["cv"] = 14090008
        comm["v"] = 14090008
        comm["chid"] = "10003505"
        comm["QIMEI"] = ""
        comm["OpenUDID"] = "abcdef1234567890abcdef1234567890"
        comm["udid"] = "abcdef1234567890abcdef1234567890"
        comm["OpenUDID2"] = "abcdef1234567890abcdef1234567890"
        comm["aid"] = "abcdef1234567890"
        comm["os_ver"] = "15"
        comm["phonetype"] = "MI 6"
        comm["devicelevel"] = "29"
        comm["newdevicelevel"] = "29"
        comm["rom"] = "xiaomi/iarim/sagit:10/eomam.200122.001/7654321:user/release-keys"
        return comm
    }

    /// QQ 音乐扫码登录：CreateQRCode 请求（v11，安卓 QqDirectMusicClient.createMusicAppQr 原样）。
    /// POST musicu.fcg 裸 URL（无 query 参数）；comm 为登录专用（ct 23 / cv 0 / v 7658 +
    /// QIMEI36 + uid "0"），与播放用的 QQDevice.comm 不同；不带 Cookie（未登录）。
    /// 响应 req_0.data：qrcodeID（非空、不含 /+#）与 qrcode（data:image/png;base64,…，逗号后解码即码图）。
    /// v13：请求体键名必须是 "music.login.LoginServer.CreateQRCode"（安卓 cgi 的
    /// module + "." + method，smali ~7506 核实）。v11 用的 req_0 是播放接口的键名，
    /// 登录模块不认——服务端拒单或回包不在 req_0 下，解析失败后静默兜底 ptlogin，
    /// 用户看到的始终是 ptlogin 码（QQ 音乐一扫就跳 QQ 下载页）。响应解析见
    /// LoginService.parseMusicQRCreateResponse（先按本键名、再兼容 req_0）。
    static func qqMusicQRCreateRequest() throws -> URLRequest {
        let body: [String: Any] = [
            "comm": qqLoginComm(tmeLoginType: nil),
            "music.login.LoginServer.CreateQRCode": [
                "module": "music.login.LoginServer",
                "method": "CreateQRCode",
                "param": [
                    "tmeAppID": "qqmusic",
                    "ct": 11,
                    "cv": 7658,
                    "v": 7658,
                ] as [String: Any],
            ] as [String: Any],
        ]
        return try qqLoginMusicRequest(body: body)
    }

    /// QQ 音乐扫码登录：Login 请求（v11，checkMusicAppQr 收到 Authorized 后调用）。
    /// param：musicid（MQTT 推送的 qqmusic_uin）、qrCodeID、token（推送的 qqmusic_key）；
    /// comm 在登录 comm 基础上加 tmeLoginType 6。响应 req_0.data 即 DirectCredential 字段
    ///（musicid / musickey / encryptUin / loginType / openid / refresh_token / access_token /
    /// expired_at / unionid / refresh_key），见 LoginService.qqMusicQRLogin。
    /// v13：请求体键名同 CreateQRCode，改成 "music.login.LoginServer.Login"（安卓 cgi
    /// 的 module + "." + method，~11417 核实；v11 的 req_0 是播放接口的键名）。
    static func qqMusicQRLoginRequest(musicId: Int64, qrCodeID: String, token: String) throws -> URLRequest {
        let body: [String: Any] = [
            "comm": qqLoginComm(tmeLoginType: 6),
            "music.login.LoginServer.Login": [
                "module": "music.login.LoginServer",
                "method": "Login",
                "param": [
                    "musicid": musicId,
                    "qrCodeID": qrCodeID,
                    "token": token,
                ] as [String: Any],
            ] as [String: Any],
        ]
        return try qqLoginMusicRequest(body: body)
    }

    /// QQ 登录专用 comm（安卓 QqDirectMusicClient.common 默认值 + override 合并后）：
    /// CreateQRCode 的 override 是 {ct: 23, cv: 0}；Login 的 override 是 {tmeLoginType: 6}。
    private static func qqLoginComm(tmeLoginType: Int?) -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 7658,
            "v": 7658,
            "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
            "tmeAppID": "qqmusic",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "uid": "0",
        ]
        if tmeLoginType == nil {
            comm["ct"] = 23
            comm["cv"] = 0
        } else if let loginType = tmeLoginType {
            comm["tmeLoginType"] = loginType
        }
        return comm
    }

    /// v21：QQ 用户数据 comm（安卓 QqDirectMusicClient.common(credential) 原样）。
    /// 与登录 comm 的区别：uid/qq 是账号 musicid、authst 是 musickey、
    /// tmeLoginType 是 Login 响应原样 loginType——用户数据接口靠这组字段认人，
    /// 缺了会被当成未登录（v20 之前 iOS 根本没有这组 comm，是每日推荐/我喜欢
    /// 加载不出来的根因之一）。
    static func qqUserDataComm(session: MusicSession) -> [String: Any] {
        // 用户数据路径（qqCGIRequest）：musickey 沿 v21 的 Cookie 反解，
        // 行为不变（每日推荐/我喜欢已真机验证可用）。
        qqUserDataComm(session: session, musicKey: qqMusicKey(from: session))
    }

    /// musicKey 显式传入版。v24：vkey 路径（qqVkeyComm）只传登录落点
    /// 直存字段 session.qqMusicKey——反解失败会静默丢 authst，是全候选
    /// result=101404 的头号嫌疑（V24-AUDIT A.4-1），vkey 不再走反解。
    static func qqUserDataComm(
        session: MusicSession, musicKey: String?
    ) -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 7658,
            "v": 7658,
            "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
            "tmeAppID": "qqmusic",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "uid": session.accountID.isEmpty ? "0" : session.accountID,
        ]
        // 安卓：凭证有效（有 musicid + musickey）时才加 qq / authst / tmeLoginType。
        if !session.accountID.isEmpty, session.accountID != "0",
           let musicKey, !musicKey.isEmpty {
            comm["qq"] = session.accountID
            comm["authst"] = musicKey
            if let loginType = qqLoginType(from: session) {
                comm["tmeLoginType"] = loginType
            }
        }
        return comm
    }

    /// v21：QQ 用户数据 cgi 请求（安卓 QqDirectMusicClient.cgi 原样）：
    /// POST musicu.fcg 裸 URL（不带 g_tk），body 键名 "<module>.<method>"，
    /// Cookie 用会话凭证整串。
    static func qqCGIRequest(
        module: String, method: String, param: [String: Any], session: MusicSession
    ) throws -> URLRequest {
        let key = "\(module).\(method)"
        var body: [String: Any] = [
            "comm": qqUserDataComm(session: session),
            key: [
                "module": module,
                "method": method,
                "param": param,
            ] as [String: Any],
        ]
        // v47：喜欢取数绑定期给 body 顶层加逐发不同的 _juhe_ts
        // 破服务端边缘缓存。此路不带 g_tk、无签名（鉴权靠
        // Cookie + comm.authst），分发器只读 comm 与模块键，
        // 未知顶层键忽略，不破签（考据见 V47-NOTES）。
        if DefaultMusicSourceAPI.bustServerCache {
            body["_juhe_ts"] = DefaultMusicSourceAPI.juheBustTimestamp
        }
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw SourceError.notConfigured("无法构造 QQ 用户数据请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let credential = session.credential, !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// v62（任务一）：QQ 写路专用 comm（安卓 QqDirectMusicClient
    /// .androidComm 同形，smali 字段名全表复核在案）：ct=11、
    /// cv=v=14098424、chid="10003505"、tmeAppID="qqmusic"、
    /// QIMEI 空串、QIMEI36 用安卓写死的同值、设备字段组
    /// （OpenUDID/udid/OpenUDID2/aid/os_ver/phonetype/
    /// devicelevel/newdevicelevel/rom）iOS 无同源取值、一律
    /// 空串（与安卓 QIMEI 空串同例）；uid=会话 accountID、
    /// qq=uin、authst=musickey、tmeLoginType 与现行
    /// qqUserDataComm 同源同门（凭证有效才带）。sid：iOS
    /// MusicSession 无 sid 字段、credential 无独立 sid 键，
    /// 无来源 → 整键省略（安卓 sid 来自其 AndroidSession
    /// 登录落点，iOS 登录链未存，见 V62-NOTES）。comm 内
    /// 无 platform 字段（安卓同）。
    static func qqAndroidWriteComm(session: MusicSession) -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 14098424,
            "v": 14098424,
            "chid": "10003505",
            "tmeAppID": "qqmusic",
            "QIMEI": "",
            "QIMEI36": "6c9d3cd110abca9b16311cee10001e717614",
            "OpenUDID": "",
            "udid": "",
            "OpenUDID2": "",
            "aid": "",
            "os_ver": "",
            "phonetype": "",
            "devicelevel": "",
            "newdevicelevel": "",
            "rom": "",
            "uid": session.accountID.isEmpty ? "0" : session.accountID,
        ]
        // 与 qqUserDataComm 同门：凭证有效（有账号 + musickey）
        // 才加 qq / authst / tmeLoginType，取源亦同（musickey
        // 走 credential 反解、loginType 走会话原样值）。
        if !session.accountID.isEmpty, session.accountID != "0",
           let musicKey = qqMusicKey(from: session), !musicKey.isEmpty {
            comm["qq"] = session.accountID
            comm["authst"] = musicKey
            if let loginType = qqLoginType(from: session) {
                comm["tmeLoginType"] = loginType
            }
        }
        return comm
    }

    /// v62（任务一）：QQ 写路专用请求（安卓 cgiAndroidWrite
    /// 同形，仅 Add/Del 写路用，读路 qqCGIRequest 一行不动）：
    /// POST musicu.fcg?format=json&g_tk=5381（常数 5381、
    /// 非 skey 哈希）；body 顶层 {"comm":…, "req_0":
    /// {"module","method","param"}}；Cookie 头只拼 uin /
    /// qqmusic_uin / qm_keyst / qqmusic_key 四键（值取会话
    /// credential 对应键，缺键退会话直存字段 qqUin /
    /// qqMusicKey，再缺整键略过）；UA 用安卓写路的
    /// "QQMusic 14090008(android 10)"。
    static func qqAndroidWriteRequest(
        module: String, method: String, param: [String: Any],
        session: MusicSession
    ) throws -> URLRequest {
        let body: [String: Any] = [
            "comm": qqAndroidWriteComm(session: session),
            "req_0": [
                "module": module,
                "method": method,
                "param": param,
            ] as [String: Any],
        ]
        guard let url = URL(string:
            "https://u.y.qq.com/cgi-bin/musicu.fcg?format=json&g_tk=5381"
        ) else {
            throw SourceError.notConfigured("无法构造 QQ 写路请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(
            "QQMusic 14090008(android 10)",
            forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        var cookiePairs: [String] = []
        let uin = qqCookieValue("uin", from: session)
            ?? session.qqUin
        if let uin, !uin.isEmpty {
            cookiePairs.append("uin=\(uin)")
        }
        let qqmusicUin = qqCookieValue("qqmusic_uin", from: session)
            ?? uin
        if let qqmusicUin, !qqmusicUin.isEmpty {
            cookiePairs.append("qqmusic_uin=\(qqmusicUin)")
        }
        let qmKeyst = qqCookieValue("qm_keyst", from: session)
            ?? session.qqMusicKey
        if let qmKeyst, !qmKeyst.isEmpty {
            cookiePairs.append("qm_keyst=\(qmKeyst)")
        }
        let qqmusicKey = qqCookieValue("qqmusic_key", from: session)
            ?? session.qqMusicKey
        if let qqmusicKey, !qqmusicKey.isEmpty {
            cookiePairs.append("qqmusic_key=\(qqmusicKey)")
        }
        if !cookiePairs.isEmpty {
            request.setValue(
                cookiePairs.joined(separator: "; "),
                forHTTPHeaderField: "Cookie")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// v49：QQ 网页端 fav 资产口请求（老 y.qq.com 个人主页
    /// fcg_get_profile_order_asset，jsososo 实证形状，考据见
    /// V49-NOTES）：GET c.y.qq.com/fav/fcgi-bin/…，query 带
    /// ct/cid/userid/reqtype/sin/ein + 网页端通用参数，g_tk
    /// 按 hash33(musickey) 计算（无 musickey 退 5381），Cookie
    /// 用会话整串。喜欢取数绑定期追加 _juhe_ts（v47 兼容，
    /// GET 口的随机参落点，服务端忽略未知 query 是 fcg 惯例）。
    static func qqFavAssetRequest(
        reqtype: Int, sin: Int, ein: Int, session: MusicSession
    ) throws -> URLRequest {
        let uin = (session.qqUin ?? session.accountID)
            .filter { $0 >= "0" && $0 <= "9" }
        var query: [String: String] = [
            "ct": "20", "cid": "205360956",
            "userid": uin, "reqtype": String(reqtype),
            "sin": String(sin), "ein": String(ein),
            "loginUin": uin, "hostUin": "0",
            "format": "json", "inCharset": "utf8",
            "outCharset": "utf-8", "notice": "0",
            "platform": "yqq.json", "needNewCode": "0",
            "g_tk": qqGTk(from: session),
        ]
        if DefaultMusicSourceAPI.bustServerCache {
            query["_juhe_ts"] = DefaultMusicSourceAPI.juheBustTimestamp
        }
        var request = try get(
            base: SourceConfiguration.default.qqBaseURL,
            path: "fav/fcgi-bin/fcg_get_profile_order_asset.fcg",
            query: query, session: session
        )
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 网页端 g_tk 标准算法：hash33(musickey)——5381 起，逐字
    /// hash += (hash << 5) + code，结果 & 0x7fffffff；会话里
    /// 没有 musickey 时退歌词口实证的无登录值 5381。
    /// v50：累加改 UInt64 溢出运算（&+ / &<<）。原 Int64 普通
    /// 算术约第 11 个字符即溢出、Swift 直接运行时 trap（进程
    /// 死、do/catch 拦不住），qm_keyst 60–120 字符 → v49 首
    /// 载构造网页口第一发请求必崩（CRASH-AUDIT #1）。位级语
    /// 义与原式逐位一致：不溢出区间结果全等，溢出后按 2^64
    /// 回绕延续同一递推，末尾掩码不变（验算例见 V50-NOTES）。
    static func qqGTk(from session: MusicSession) -> String {
        guard let key = qqMusicKey(from: session), !key.isEmpty else {
            return "5381"
        }
        var hash: UInt64 = 5381
        for scalar in key.unicodeScalars {
            hash = hash &+ ((hash &<< 5) &+ UInt64(scalar.value))
        }
        return String(hash & 0x7fffffff)
    }

    /// 从会话 Cookie 串里取 musickey（qm_keyst 优先，退 qqmusic_key）。
    /// v24：仅用户数据 comm（qqUserDataComm 无参版）还在用；vkey 的
    /// authst 已改直存字段 session.qqMusicKey，禁止从这里取（反解失败
    /// 静默丢 authst 是 101404 头号嫌疑，见 V24-AUDIT A.4-1）。
    private static func qqMusicKey(from session: MusicSession) -> String? {
        qqCookieValue("qm_keyst", from: session) ?? qqCookieValue("qqmusic_key", from: session)
    }

    /// comm 的 tmeLoginType：优先会话里存的 Login 响应原样值；
    /// v20 旧会话没存字段，但它的 Cookie 里 login_type 正是原样值，兜底解析。
    private static func qqLoginType(from session: MusicSession) -> Int? {
        if let loginType = session.qqLoginType { return loginType }
        if let raw = qqCookieValue("login_type", from: session) { return Int(raw) }
        return nil
    }

    private static func qqCookieValue(_ name: String, from session: MusicSession) -> String? {
        guard let credential = session.credential, !credential.isEmpty else { return nil }
        for pair in credential.components(separatedBy: ";") {
            let kv = pair.components(separatedBy: "=")
            if kv.count >= 2,
               kv[0].trimmingCharacters(in: .whitespaces) == name {
                let value = kv[1...].joined(separator: "=")
                    .trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// QQ 登录类 musicu.fcg 请求：裸 URL、无 Cookie、Content-Type application/json。
    private static func qqLoginMusicRequest(body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw SourceError.notConfigured("无法构造 QQ 登录请求")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// 歌词请求。
    /// QQ：实测必须带 `Referer: https://y.qq.com/portal/player.html` 与 g_tk=5381，
    /// 否则返回 retcode -1310；v1 缺这两个，已补。
    /// v23（工作流 E）：按安卓 QqDirectMusicClient 歌词请求原样补齐参数与
    /// UA——v22 只带 songmid/format/g_tk 三个参数且无 User-Agent（get 只带
    /// Accept-Encoding），服务端对这种“裸”请求返回空歌词/拒单，真机上
    /// 主流歌也显示「暂无歌词」。安卓全套：songmid、g_tk=5381、loginUin=0、
    /// hostUin=0、format=json、inCharset=utf8、outCharset=utf-8、
    /// platform=yqq，头带 Referer 与 UA "QQMusic 2005000982(android 15) (Phone)"。
    /// 网易：中继 ncm/lyric，实测返回结构化歌词 `{"lines":[{"t":毫秒,"txt":"..."}]}`，
    /// 解码见 SourceResponseDecoder.lyricText。
    static func lyricsRequest(song: Song, config: SourceConfiguration) throws -> URLRequest {
        switch song.source {
        case .qq:
            var request = try get(
                base: config.qqLyricURL, path: "",
                query: [
                    "songmid": song.id, "g_tk": "5381",
                    "loginUin": "0", "hostUin": "0",
                    "format": "json", "inCharset": "utf8",
                    "outCharset": "utf-8", "platform": "yqq",
                ],
                session: nil
            )
            request.setValue(
                "https://y.qq.com/portal/player.html", forHTTPHeaderField: "Referer"
            )
            request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
            return request
        case .netease:
            // 已核实：中继 ncm/lyric，实测返回结构化歌词 {"lines":[...]}。
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/lyric",
                query: ["id": song.id],
                session: nil
            )
        case .kugou:
            // 酷狗歌词走 KugouClient 直连，本路不达（仅为穷举完整）。
            throw SourceError.notConfigured("酷狗歌词走 KugouClient 直连")
        case .qishui:
            throw SourceError.notConfigured("汽水歌词走 SodaClient 直连")
        case .kugouLite:
            throw SourceError.notConfigured("概念版歌词走 KugouLiteClient 直连")
        case .migu:
            throw SourceError.notConfigured("咪咕歌词走 MiguClient 直连")
        }
    }

    /// 推荐请求。
    /// 网易：中继 `ncm/personalized/newsong`，实测免登录可用，返回 `{"result":[{"song":{...}}]}`。
    /// 每日推荐（`ncm/recommend/songs`）与歌单推荐（`ncm/recommend/resource`）实测需登录，
    /// 未登录时用新歌推荐兜底，不另外弹错。
    /// QQ：v21 起已登录走 qqUserSections（RecommendFeed + DissInfo，安卓同款），
    /// 不经本方法；未登录时仍抛错走 RecommendationsService 的本地快捷搜索兜底。
    static func recommendationsRequest(
        source: MusicSource, config: SourceConfiguration
    ) throws -> URLRequest {
        switch source {
        case .qq:
            throw SourceError.notConfigured("QQ 推荐端点未核实，走本地兜底")
        case .netease:
            return try get(
                base: config.neteaseRelayBaseURL, path: "ncm/personalized/newsong",
                query: [:], session: nil
            )
        case .kugou:
            // 酷狗猜你喜欢（FM 口）留三期，一期无推荐面。
            throw SourceError.notConfigured("酷狗音乐没有推荐")
        case .qishui:
            throw SourceError.notConfigured("汽水推荐走 SodaClient 直连")
        case .kugouLite, .migu:
            throw SourceError.notConfigured("第三方平台不展示推荐")
        }
    }

    private static func get(
        base: URL, path: String,
        query: [String: String],
        session: MusicSession?
    ) throws -> URLRequest {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        // v14：QQ 基址 https://c.y.qq.com 没有路径，basePath 为 ""，appendingPathComponent
        // 得 "soso/fcgi-bin/client_search_cp"（无前导 "/"），URLComponents.url 为 nil →
        // 抛“无法构造请求地址”。网易中继基址带路径 /cm 所以没事。带 host 的 URL 路径
        // 必须以 "/" 开头，拼好后统一补齐（空路径时补成 "/"）。
        var joined = path.isEmpty ? basePath : (basePath as NSString)
            .appendingPathComponent(path)
        if !joined.hasPrefix("/") { joined = "/" + joined }
        components?.path = joined
        components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else {
            throw SourceError.notConfigured("无法构造请求地址：\(base)/\(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 与安卓侧下载 fetch 一致：只带 Accept-Encoding: identity。
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let credential = session?.credential, !credential.isEmpty {
            request.setValue(credential, forHTTPHeaderField: "Cookie")
        }
        return request
    }
}

/// QQ 请求用的设备标识与请求头（按安卓 QqDirectMusicClient 原样复现）。
/// QIMEI / 机型 / ROM 串都是 smali 里的固定值（安卓侧本身就是伪造的固定设备指纹）。
enum QQDevice {
    /// QQ 安卓客户端 UA（smali 核实）。
    static let userAgent = "QQMusic 2005000982(android 15) (Phone)"

    /// 32 位 hex 随机 guid（QqDirectMusicClient.randomGuid：abcdef0123456789 字符集）。
    static func randomGUID() -> String {
        let hex = "abcdef0123456789"
        return String((0..<32).map { _ in hex.randomElement() ?? "a" })
    }

    /// musicu.fcg 的 comm 对象（安卓侧固定设备指纹 + uin）。
    static func comm(uin: String) -> [String: Any] {
        [
            "ct": 24,
            "cv": "0",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "notice": 0,
            "platform": "yqq.json",
            "needNewCode": 1,
            "uin": uin,
            "chid": "10003505",
            "QIMEI": "abcdef1234567890abcdef1234567890",
            "OpenUDID": randomGUID(),
            "os_ver": "15",
            "phonetype": "MI 6",
            "devicelevel": "29",
            "newdevicelevel": "29",
            "rom": "xiaomi/iarim/sagit:10/eomam.200122.001/7654321:user/release-keys",
        ]
    }
}

/// 搜索 / 推荐响应的 JSON 解码。解码容错：字段缺失时跳过该项，不整体失败。
enum SearchResponseDecoder {

    static func songs(from data: Data, source: MusicSource) throws -> [Song] {
        let json = try JSONSerialization.jsonObject(with: data)
        // 尽量从多种常见结构里找歌曲数组；找不到返回空数组（不抛错，
        // 搜索无结果与解析失败要区分：解析失败由调用方按 invalidResponse 处理）。
        let items = extractSongDicts(from: json)
        return items.compactMap { Song(from: $0, source: source) }
    }

    static func recommendationSections(from data: Data, source: MusicSource) throws -> [RecommendationSection] {
        let json = try JSONSerialization.jsonObject(with: data)
        let items = extractSongDicts(from: json)
        let songs = items.compactMap { Song(from: $0, source: source) }
        guard !songs.isEmpty else { return [] }
        return [RecommendationSection(title: "推荐歌曲", items: songs.map { RecommendationItem(title: $0.title, subtitle: $0.artist, song: $0, keyword: nil) })]
    }

    private static func extractSongDicts(from json: Any) -> [[String: Any]] {
        // data / list / songs / result.songs 等多种包法都试一遍。
        if let dict = json as? [String: Any] {
            for key in ["data", "list", "songs", "result"] {
                if let arr = dict[key] as? [[String: Any]] {
                    // 新歌推荐的包法：result 是 [{"song": {...}}, ...]。
                    if arr.first?["song"] is [String: Any] {
                        return arr.compactMap { $0["song"] as? [String: Any] }
                    }
                    return arr
                }
                if let inner = dict[key] as? [String: Any],
                   let arr = inner["songs"] as? [[String: Any]] { return arr }
            }
            if let arr = dict["data"] as? [String: Any],
               let songs = arr["song"] as? [String: Any],
               let list = songs["list"] as? [[String: Any]] { return list }
        }
        if let arr = json as? [[String: Any]] { return arr }
        return []
    }
}

/// 取播放地址响应的解码：从响应里找出可用 URL；找不到返回 nil（调用方抛 noURLReturned）。
enum SourceResponseDecoder {

    static func audioSource(
        from data: Data, song: Song, quality: AudioQuality, allowDolby: Bool
    ) throws -> AudioSource? {
        let json = try JSONSerialization.jsonObject(with: data)
        guard var urlString = extractURL(from: json) else {
            return nil
        }
        // v22（共享播放层）：Info.plist 无 ATS 例外，http 明文地址会被
        // AVPlayer 静默拦截（item 直接 .failed）——网易 CDN（music.126.net）
        // 默认下发的就是 http 地址，取到址也播不了；QQ sip 同理可为 http。
        // 两家 CDN 都支持 https，统一在解码出口升 https，一处覆盖两边。
        if urlString.hasPrefix("http://") {
            urlString = "https://" + String(urlString.dropFirst("http://".count))
        }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        let dict = json as? [String: Any]
        let dataDict = (dict?["data"] as? [String: Any])
            ?? (dict?["data"] as? [[String: Any]])?.first
        return AudioSource(
            url: url,
            md5: dataDict?["md5"] as? String,
            format: dataDict?["type"] as? String ?? dataDict?["format"] as? String,
            quality: quality,
            isDolby: allowDolby,
            isFromCache: false,
            cacheKey: nil
        )
    }

    /// 歌词文本提取：QQ 返回 JSON（lyric 字段为 base64），网易 EAPI 返回
    /// JSON（{lrc:{lyric:"…"}}），旧中继可直回纯 LRC 文本。
    /// v32（BUG 2 重写）：**先按 JSON 结构解码**，解不出才考虑纯文本。
    /// 旧实现先嗅探原文含 "[00:"/"[01:" 就把整包原文当 LRC 返回 — 网易
    /// EAPI 的 JSON 里 lrc.lyric 自带时间标签，嗅探必然命中，整包 JSON
    /// 被送进 LRC 解析器：解析器在「一行」JSON 里匹配到全部时间标签、
    /// 每条都取最后一个标签之后的文本（JSON 尾巴，带字面 \n 与 "}}），
    /// 于是每首网易歌的歌词都是同一句残片重复十几行（2026-11-29 录像
    /// 实证）。现在：是 JSON 就只按结构取字段，取不到返回 nil，绝不
    /// 回退原文；非 JSON 才走纯 LRC 文本嗅探。
    static func lyricText(from data: Data, source: MusicSource) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data),
           let dict = json as? [String: Any] {
            // 网易中继的结构化歌词：{"lines": [{"t": 毫秒, "txt": "..."}]} → 转成 LRC。
            if let lines = dict["lines"] as? [[String: Any]], !lines.isEmpty {
                let lrcLines = lines.compactMap { line -> String? in
                    guard let ms = line["t"] as? TimeInterval,
                          let txt = line["txt"] as? String else { return nil }
                    let totalSeconds = ms / 1000
                    let minutes = Int(totalSeconds / 60)
                    let seconds = totalSeconds - Double(minutes * 60)
                    return String(format: "[%02d:%05.2f]%@", minutes, seconds, txt)
                }
                guard !lrcLines.isEmpty else { return nil }
                return lrcLines.joined(separator: "\n")
            }
            for key in ["lyric", "lrc", "data"] {
                if let value = dict[key] as? String {
                    if let decoded = Data(base64Encoded: value),
                       let text = String(data: decoded, encoding: .utf8) {
                        return text
                    }
                    return value
                }
                if let inner = dict[key] as? [String: Any],
                   let value = inner["lyric"] as? String {
                    if let decoded = Data(base64Encoded: value),
                       let text = String(data: decoded, encoding: .utf8) {
                        return text
                    }
                    return value
                }
            }
            // 是 JSON 但没解出歌词字段：无歌词，不许把原文当 LRC。
            return nil
        }
        // 非 JSON：才可能是直回的纯 LRC 文本。
        if let text = String(data: data, encoding: .utf8),
           text.contains("[00:") || text.contains("[01:") {
            return text
        }
        return nil
    }

    private static func extractURL(from json: Any) -> String? {
        // 1. 顶层 url
        if let dict = json as? [String: Any] {
            if let url = dict["url"] as? String, !url.isEmpty { return url }
            // 2. data.url / data[0].url（网易 player/url 的包法）
            if let dataDict = dict["data"] as? [String: Any],
               let url = dataDict["url"] as? String, !url.isEmpty { return url }
            if let dataArray = dict["data"] as? [[String: Any]],
               let url = dataArray.first?["url"] as? String, !url.isEmpty { return url }
            // 3. QQ vkey 的包法：req.data.sip + midurlinfo[0].purl。
            // v22：键名与安卓同款 "music.vkey.GetVkey.UrlGetVkey"（兼容旧 req_0）；
            // purl 为空时按安卓顺序退 wifiurl / flowurl；sip 优先取 https 条目，
            // 拼出的地址若是 http 升 https（Info.plist 无 ATS 例外，http 会被
            // AVPlayer 静默拦截）。
            let req = (dict["music.vkey.GetVkey.UrlGetVkey"] as? [String: Any])
                ?? (dict["req_0"] as? [String: Any])
            if let reqData = req?["data"] as? [String: Any],
               let sips = reqData["sip"] as? [String],
               let sip = sips.first(where: { $0.hasPrefix("https://") }) ?? sips.first,
               let midurlinfo = reqData["midurlinfo"] as? [[String: Any]],
               let firstInfo = midurlinfo.first {
                for key in ["purl", "wifiurl", "flowurl"] {
                    if let part = firstInfo[key] as? String, !part.isEmpty {
                        var full = sip + part
                        if full.hasPrefix("http://") {
                            full = "https://" + String(full.dropFirst("http://".count))
                        }
                        return full
                    }
                }
            }
        }
        return nil
    }
}

private extension Song {
    /// 从搜索响应的字典构造 Song。字段名按两家上游常见写法容错匹配。
    init?(from dict: [String: Any], source: MusicSource) {
        // v25（审计 A.1）：id 取数链按安卓 QqMusicParsing.song() 补齐——
        // 真 songmid 的键序是 qq_mid → mid → songmid → song_mid →
        // track_mid，先查嵌套 track/song/songInfo 对象、再查顶层。
        // 搜索条目是新格式（id 为数字、真 songmid 在 mid 字段里），
        // v24 及之前全程没读 mid，数字 id 被当成 songmid 拼进取址
        // filename 与 param.songmid → 服务端对不上文件、逐首 101404。
        // 数字 id 只作取不到任何 mid 键时的兜底（网易条目本就只有
        // 数字 id，不受影响）。
        let midKeys = ["qq_mid", "mid", "songmid", "song_mid", "track_mid"]
        let containers: [[String: Any]] = [
            dict["track"] as? [String: Any],
            dict["song"] as? [String: Any],
            dict["songInfo"] as? [String: Any],
            dict,
        ].compactMap { $0 }
        var resolvedID: String?
        midSearch: for key in midKeys {
            for container in containers {
                if let value = container[key] as? String, !value.isEmpty {
                    resolvedID = value
                    break midSearch
                }
            }
        }
        if resolvedID == nil {
            if let value = dict["id"] as? Int { resolvedID = String(value) }
            else if let value = dict["id"] as? String { resolvedID = value }
            else if let value = dict["songid"] as? String { resolvedID = value }
            else if let value = dict["songid"] as? Int { resolvedID = String(value) }
        }
        let id = resolvedID
        guard let id, !id.isEmpty else { return nil }

        let title = (dict["songname"] as? String)
            ?? (dict["name"] as? String)
            ?? (dict["title"] as? String)
            ?? ""
        guard !title.isEmpty else { return nil }

        var artist = ""
        if let value = dict["singer"] as? String { artist = value }
        else if let singers = dict["singer"] as? [[String: Any]] {
            artist = singers.compactMap { $0["name"] as? String }.joined(separator: " / ")
        } else if let artists = dict["artists"] as? [[String: Any]] {
            artist = artists.compactMap { $0["name"] as? String }.joined(separator: " / ")
        } else if let ar = dict["ar"] as? [[String: Any]] {
            // 网易 cloudsearch / 新歌推荐：ar: [{name}]。
            artist = ar.compactMap { $0["name"] as? String }.joined(separator: " / ")
        } else if let value = dict["artist"] as? String { artist = value }

        let album = (dict["albumname"] as? String)
            ?? (dict["album"] as? [String: Any])?["name"] as? String
            ?? (dict["al"] as? [String: Any])?["name"] as? String
        let duration = (dict["interval"] as? TimeInterval)
            ?? (dict["duration"] as? TimeInterval).map { $0 / 1000 }
            ?? (dict["dt"] as? TimeInterval).map { $0 / 1000 }
            ?? 0
        // v138：封面解析加宽（真机实证收藏行封面全空）。
        // 旧口径只认顶层 cover/albumpic/albummid 与
        // al.picUrl：QQ 收藏 DissInfo 条目的专辑在嵌套
        // album{mid,name} 里、顶层无 albummid → coverURL
        // 恒 nil；网易部分条目 picUrl 在 album 嵌套里。
        // 现按容器链（track/song/songInfo/顶层）逐层找
        // 直链键与专辑嵌套，http 直链统一升 https
        // （ATS 挡明文，见 Song.resolvedCoverURL）。
        var coverURL: URL?
        coverSearch: for container in containers {
            for key in ["cover", "albumpic", "picUrl", "pic_url", "imgurl"] {
                if let value = container[key] as? String,
                   let url = Song.normalizedCoverURL(value) {
                    coverURL = url
                    break coverSearch
                }
            }
            for albumKey in ["album", "al", "albuminfo"] {
                guard let albumDict = container[albumKey] as? [String: Any]
                else { continue }
                for key in ["picUrl", "cover", "albumpic", "imgurl"] {
                    if let value = albumDict[key] as? String,
                       let url = Song.normalizedCoverURL(value) {
                        coverURL = url
                        break coverSearch
                    }
                }
                // QQ 专辑 mid 拼 y.qq.com 图（安卓同款
                // T002R300x300M000 前缀）。
                for key in ["mid", "albummid", "albumMid", "album_mid"] {
                    if let value = albumDict[key] as? String, !value.isEmpty {
                        coverURL = URL(string: "https://y.qq.com/music/photo_new/T002R300x300M000\(value).jpg")
                        break coverSearch
                    }
                }
            }
            for key in ["albummid", "albumMid", "album_mid"] {
                if let value = container[key] as? String, !value.isEmpty {
                    coverURL = URL(string: "https://y.qq.com/music/photo_new/T002R300x300M000\(value).jpg")
                    break coverSearch
                }
            }
        }

        // QQ 的 mediaMid（取播放地址的文件名用；网易没有）。
        // v23（工作流 A）：按安卓 QqMusicParsing 原样——先读嵌套 file 对象
        // 里的 media_mid / mediaMid / strMediaMid，再退顶层
        // qq_media_mid / media_mid / mediaMid / strMediaMid。v22 及之前只读
        // 顶层 media_mid / strMediaMid，而 DissInfo 歌单条目（每日推荐 /
        // 我喜欢）的 media_mid 藏在 file 对象里 → mediaMid 恒为 nil →
        // filename 用 songmid 拼两遍 → 服务端 code=0 但 purl 为空、播不了。
        let fileDict = dict["file"] as? [String: Any]
        let mediaMid = (fileDict?["media_mid"] as? String)
            ?? (fileDict?["mediaMid"] as? String)
            ?? (fileDict?["strMediaMid"] as? String)
            ?? (dict["qq_media_mid"] as? String)
            ?? (dict["media_mid"] as? String)
            ?? (dict["mediaMid"] as? String)
            ?? (dict["strMediaMid"] as? String)

        // v28：收藏时间（安卓 FavoriteTimeKt 同款）——从条目及其
        // 嵌套容器里提取，首页合并收藏按它交错排序；搜索等场景
        // 一般没有这些键，提取为 0 即不带。
        let favoriteTime = Song.extractFavoriteTime(from: containers)

        // v35（ITEM I）：QQ 收藏写接口要数字 songId + songType，
        // 与 songmid 是两回事，解析时从条目里顺手留下（id/songid

        var qqNumericId: Int64?
        var qqSongType: Int?
        if source == .qq {
            for container in containers {
                if qqNumericId == nil {
                    if let value = container["id"] as? Int { qqNumericId = Int64(value) }
                    else if let value = container["songid"] as? Int { qqNumericId = Int64(value) }
                    else if let value = container["id"] as? String { qqNumericId = Int64(value) }
                    else if let value = container["songid"] as? String { qqNumericId = Int64(value) }
                }
                if qqSongType == nil, let value = container["type"] as? Int {
                    qqSongType = value
                }
            }
        }

        self.init(
            id: id, title: title, artist: artist, album: album,
            source: source, duration: duration, coverURL: coverURL,
            mediaMid: mediaMid,
            qqNumericId: qqNumericId, qqSongType: qqSongType,
            favoriteTime: favoriteTime == 0 ? nil : favoriteTime
        )
    }
}
