import Foundation
import UIKit

/// 歌单引用（v23 工作流 D）：推荐歌单区的项指向一个平台歌单，
/// 点开时再拉歌单内歌曲打开歌单页。v28：加 Codable（首页缓存落盘用）。
struct PlaylistRef: Equatable, Codable {
    var source: MusicSource
    var id: String
    var title: String

    /// QQ/网易不用，保持 nil（默认值，不影响既有构造点）。
    var ownerID: String? = nil
}

/// 推荐内容：一组 + 若干项。项要么是一首歌（可直接播），要么是一个关键词
///（点按后按关键词搜索——用于本地兜底内容，保证推荐区在任何情况下都有可点的东西），
/// 要么是一个歌单引用（v23：推荐歌单区），要么是占位行（v23：某平台该区
/// 内容需登录而用户未登录时明示「登录后可见」，不造假内容）。
struct RecommendationItem: Identifiable {
    let id = UUID()
    var title: String
    var subtitle: String?
    var song: Song?
    var keyword: String?
    var playlist: PlaylistRef?
    /// 占位行：点按无动作，文案明示原因（如「登录网易云后可见」）。
    var isPlaceholder: Bool = false
    /// 来源标签兜底（歌曲/歌单项可由 song/playlist 的 source 推出，
    /// 占位行用这个字段标明是哪个平台）。
    var sourceTag: String?

    /// v35（ITEM K）：歌曲带 sourceLabel（如「网易云盘」）时优先用它。
    var displaySourceTag: String? {
        song?.sourceLabel ?? song?.source.displayName
            ?? playlist?.source.displayName ?? sourceTag
    }
}

/// v35（ITEM I）：全 App 共享的「真收藏」状态——首页加载把合并
/// 收藏（不含云盘歌，云盘不是点赞收藏）灌进来，播放页爱心据此
/// 显示状态、点击乐观翻转、写接口失败再回滚。键 = source|id
/// （与 HomeView.favoriteKeySet 同口径）。
final class FavoritesState: ObservableObject {
    static let shared = FavoritesState()

    @Published private(set) var songs: [Song] = []

    private init() {}

    private static func matches(_ favorite: Song, _ song: Song) -> Bool {
        favorite.source == song.source && favorite.id == song.id
    }

    func matchingFavorite(for song: Song) -> Song? {
        songs.first { Self.matches($0, song) }
    }

    func contains(_ song: Song) -> Bool {
        matchingFavorite(for: song) != nil
    }

    /// v65（任务一）：后台对账的失败提示暂存（如 QQ 待定
    /// 删除超时回滚）——那时没有调用方在等结果，失败经这
    /// 里由播放页 / 首页的提示位展示，新一次点按时清除。
    @Published private(set) var failureNotice: String?

    func noteFailureNotice(_ text: String) {
        if Thread.isMainThread {
            failureNotice = text
        } else {
            Task { @MainActor in self.failureNotice = text }
        }
    }

    func clearFailureNotice() {
        if Thread.isMainThread {
            failureNotice = nil
        } else {
            Task { @MainActor in self.failureNotice = nil }
        }
    }

    /// 首页每次拿到真实合并收藏后整份替换（云盘歌滤掉：它们进
    /// 合并列表只是展示与排序口径，不代表已点赞）。
    /// v65（任务一）：QQ 待定删除的歌服务端列表里仍在，但
    /// 待定期内不得把爱心复活——发布时一并滤掉（对账落库
    /// 后服务端列表自然不再含它；超时回滚摘待定后恢复）。
    func replace(_ merged: [Song]) {
        let likes = merged.filter {
            $0.sourceLabel == nil
                && !DefaultMusicSourceAPI.isQQPendingDelete($0)
        }
        if Thread.isMainThread {
            songs = likes
        } else {
            Task { @MainActor in self.songs = likes }
        }
    }

    /// 乐观翻转（爱心点击立刻调用；写接口失败由调用方再翻回来）。
    func set(_ song: Song, collected: Bool) {
        let apply = {
            if collected {
                if !self.contains(song) { self.songs.insert(song, at: 0) }
            } else {
                self.songs.removeAll { Self.matches($0, song) }
            }
        }
        if Thread.isMainThread { apply() } else {
            Task { @MainActor in apply() }
        }
    }
}

/// v35（ITEM J/K）：网易云盘最近一次拉取的共享快照——homeFeed
/// 拉到的那一份同时供云盘页复用，云盘页打开时不再重复请求；
/// 云盘页自己刷新（下拉/重进）时更新这里，首页合并列表下次
/// homeFeed 时再同步。
final class NeteaseCloudStore: ObservableObject {
    static let shared = NeteaseCloudStore()

    @Published private(set) var songs: [Song] = []
    @Published private(set) var failure: String?
    @Published private(set) var loaded = false

    private init() {}

    func replace(songs newSongs: [Song], failure newFailure: String?) {
        if Thread.isMainThread {
            songs = newSongs
            failure = newFailure
            loaded = true
        } else {
            Task { @MainActor in
                self.songs = newSongs
                self.failure = newFailure
                self.loaded = true
            }
        }
    }

    /// v36（ITEM P2）：拉取失败时只记原因、绝不动已有歌曲——此前
    /// homeFeed 失败也整份 replace(songs: [])，云盘入口徽标变 0 首，
    /// 与收藏列表里仍在的云盘歌自相矛盾（录屏实证）。已有歌曲时
    /// 连 failure 也不覆盖（列表是好的，别挂过期错误）；仅在商店
    /// 还没有歌时记下原因，供云盘页显示。
    func noteFailure(_ newFailure: String?) {
        guard let newFailure else { return }
        let apply = {
            guard self.songs.isEmpty else { return }
            self.failure = newFailure
            self.loaded = true
        }
        if Thread.isMainThread { apply() } else {
            Task { @MainActor in apply() }
        }
    }
}

struct RecommendationSection: Identifiable {
    let id = UUID()
    var title: String
    var items: [RecommendationItem]
    /// v23：本区完整歌曲列表（收藏歌曲区显示有上限，「全部 >」与点开
    /// 歌单页时用完整列表）；nil 时用 items 里的歌曲。
    var allSongs: [Song]? = nil
}

/// 首页推荐服务。
/// 先调音源的推荐接口；接口不可用或返回空时，用本地快捷搜索兜底
///（明确标注为本地内容，不是服务器推荐）。
final class RecommendationsService: ObservableObject {
    @Published private(set) var sections: [RecommendationSection] = []
    @Published private(set) var isLoading = false
    /// v21：最近一次加载的诊断（QQ 用户数据的逐项成败与服务端 code）。
    /// 首页推荐区底部小字显示——失败时不再像 v20 之前那样静默换成本地兜底、
    /// 用户和开发都看不到原因。
    @Published private(set) var lastDiagnostic: String?

    /// v36（ITEM P2）：加载代次——每次真正发起拉取 +1，只有最新
    /// 一代的结果允许发布。旧版无任何串行化：.task / 下拉刷新 /
    /// sessions 变更三路可并发或互相取消，慢的那次（常是被取消、
    /// 全槽失败的那次）反而最后落地，把失败墙 + 清零计数盖到好
    /// 数据上（录屏实证）。被取消或被取代的加载一律不发布。
    private var loadGeneration = 0

    /// v28（用户 11-29 11:39 追加）：缓存的账号键与刷新时间（内存侧）。

    /// 平台登录/退出/换号都会让键变化 → 旧缓存立即作废、强制刷新，
    /// 绝不串号。刷新时间用于 10 分钟 TTL（切后台回来不无条件重拉）。
    private var lastAccountKey: String?
    private var lastRefreshAt: Date?
    /// 缓存有效期：10 分钟内且账号键未变、非强制时直接用缓存不发请求。
    private static let cacheTTL: TimeInterval = 600

    /// v43（ITEM W2）：上次「收藏同步成功」的时间——全量 load 发布
    /// 真实内容、或前台重验发布时更新；init 读到落盘缓存时以缓存
    /// 时间起算。前台重验的短阈值闸看它，不看 lastRefreshAt
    /// （后者在刷新失败时也会被 load 更新，不能代表收藏新鲜）。
    private var lastFavoritesSyncAt: Date?
    /// v43（ITEM W2）立、v44 订正、v45 再缩：前台重验合并窗——回
    /// 前台/回首页标签每次都重验，仅当上次收藏同步完成不足 1 秒
    /// 时合并跳过（防 scenePhase 与切标签两路同刻触发的重复请求；
    /// 用户 19:31 指定 1–2 秒，取 1 秒）。v43 的 60 秒闸实测挡住
    /// 的正是「原平台取消后立刻切回」的那一次（距冷启动同步常
    /// 不足 60 秒），v44 起不再设新鲜度门槛。
    private static let favoritesRevalidateThreshold: TimeInterval = 1
    /// v43（ITEM W2）：重验在途标记，防 scenePhase 与切标签两路
    /// 触发叠跑（合并窗也会挡住紧随其后的第二次）。
    private var favoritesRevalidationInFlight = false
    /// v45：全量 load 在途标记——load 领代次时置位、收尾时按代次
    /// 清除。前台重验见到它直接让路（见 revalidateFavoritesIfStale）：
    /// 全量 load 本就含收藏同步，是重验的超集；若不让路，重验领
    /// 新一代会把在途的手动下拉 load 的发布资格作废（v44 实测：
    /// 手动刷新跑完却不留痕、诊断戳停在自动同步，见 V45-NOTES）。
    private var loadInFlight = false
    /// v46：短促连验的轮次令牌——前台触发（burstStep=0）领新令
    /// 牌、全量 load 领代次时一并作废旧令牌；连验步携带令牌、
    /// 入口核对不符即静默终止。保证同一时刻只有一轮连验活着，
    /// 且新前台触发 / 全量 load 任一发生旧轮整轮作废。
    /// v56：阶梯步已无人排程，本令牌只保留「新触发/load 作废
    /// 旧轮」的入口语义（revalidateFavoritesIfStale 的
    /// burstStep/burstSeries 形参随之成为兼容壳，恒以 0 领新
    /// 令牌进入），持续追赶改由下面的指纹快轮询承担。
    private var favoritesBurstSeries = 0
    /// v56：快轮询任务（前台专属，单例）——启动时先 cancel
    /// 旧任务再建新任务，永不重入堆叠；退后台经
    /// stopFastPolling 取消并清上下文，任务自带循环在取消后
    /// 一步内退出，无泄漏。
    private var favoritesPollTask: Task<Void, Never>?
    /// v56：快轮询上下文——启动时的 api 与三会话快照 + 账号
    /// 键。会话变更（登录/退出）后旧上下文由 tick 的账号键
    /// 核对自停，新触发以新会话重启。
    private var favoritesPollContext: (
        api: MusicSourceAPI, qq: MusicSession?,
        netease: MusicSession?, kugou: MusicSession?, key: String
    )?
    /// v56：各槽基线指纹（槽键 "qq"/"ne"）——轮询启动
    /// 后第一 tick 的指纹只记基线不触发；之后任一槽与基线
    /// 不同即触发全量重验，触发前先把本 tick 指纹采纳为新
    /// 基线。账号键变化时整份重置。
    private var favoritesPollBaseline: [String: String] = [:]
    /// v56：前台指纹快轮询间隔（秒）——用户 2026-11-30 10:31
    /// 要求三平台同步尽量压缩到 2 秒（自切回聚合起算）。取代
    /// v46 连验阶梯（+3/+8/+15/+30/+60s）与 v47 的 30 秒心跳：
    /// 设备实测旧节奏下网易约 10 秒才更新；新节奏下前台每
    /// 2 秒对三槽各做一次便宜指纹调用（见 favoritesFingerprints），
    /// 指纹一变立刻走既有全量重验发布，不再逐级等阶梯/心跳。
    private static let favoritesPollInterval: TimeInterval = 2
    /// v152：30 秒无条件全量兜底撤销——用户口径同步只在
    /// 冷启动/手动/回前台各一次，周期性整份替换正是主页
    /// 闪动源之一。指纹漏检（等量换歌且头部/计数不变）
    /// 由回前台重验与手动下拉兜底，不再靠定时全量。
    /// v57：指纹触发待补跑槽——tick 探到某槽指纹变化、但当时
    /// 有全量 load / 重验在途（触发被让路）时把槽记在这里，
    /// load / 重验收尾由 drainPendingSlotRefresh 立刻补跑，
    /// 绝不静默丢弃（v56 楔住机制之一：tick 先采纳基线再触发、
    /// 触发被早期返回吞掉后变化永不重检，见 V57-NOTES）。
    private var favoritesPollPendingSlots: Set<String> = []
    /// v57：load 结果被代际门取代 / 任务取消丢弃的累计计数——
    /// 每次丢弃 +1 并盖进页脚「弃N」段，手动刷新未达另盖
    /// 「手动未达」段。v56 时丢弃无痕：同步戳冻结、探针逐字
    /// 不变，看起来像平台没更新，实为自家发布被静默吞掉。
    private var loadDiscardCount = 0
    /// v58：手动强制刷新在途标志——forceManualRefresh 置位、
    /// 手动 load 收尾（发布/丢弃两路）清除。在途期间 load()
    /// 对非手动调用直接让路返回：自动路（.task 初拉、
    /// scenePhase 重验 fallback 的全量 load）不再领代次顶掉
    /// 手动（用户定：手动刷新 = 强制刷新，最高优先级必达）。
    private var manualRefreshInFlight = false
    /// v58：手动强制刷新的非托管任务句柄——下拉的
    /// .refreshable 闭包跑在 SwiftUI 托管任务里，视图重建/
    /// 再次下拉/场景切换都会把它取消，连带把 load 的整条
    /// 取数链协作式取消（v57 设备实证「手动未达 任务取消」）。
    /// 手动 load 改跑在服务持有的非结构化 Task 里，下拉方
    /// 只 await 其 value：托管任务被取消不传染非托管任务，
    /// load 内 Task.isCancelled 恒 false、必跑到发布关。
    /// 并发再下拉合并到同一句柄，不叠跑、不互顶。
    private var manualRefreshTask: Task<Void, Never>?

    /// v59（任务一）：收敛任务与代际令牌（按槽）——发布后对账

    /// 为该槽启一条有界收敛循环（convergenceLoop）：任务存
    /// 这里、令牌 +1 即作废旧循环（新触发/新发布接管时递增，
    /// 循环每轮自核令牌，过期即停）。
    private var convergenceTasks: [String: Task<Void, Never>] = [:]
    private var convergenceTokens: [String: Int] = [:]

    /// 判据是「ID 集发生变化」（服务端分钟级分步传播）：发布
    /// 的哈希与上次不同才启长收敛；首次发布只记基线不启
    /// （与快轮询基线同口径）。

    init() {
        // 启动即渲染缓存：用当前会话算账号键，键对得上就把落盘的
        // 首页数据先同步填进 sections——App 打开主页立刻有内容，
        // 不再整页白屏转圈等网络（用户 11-29 11:39）。
        let store = SessionStore.shared
        let key = Self.accountKey(
            qq: store.session(for: .qq),
            netease: store.session(for: .netease),
            kugou: store.session(for: .kugou)
        )
        if let cached = HomeFeedCacheStore.load(matchingKey: key) {
            sections = cached.sections
            lastDiagnostic = cached.diagnostic
            lastAccountKey = key
            lastRefreshAt = cached.savedAt
            // v43（ITEM W2）：落盘缓存里的收藏即视为在 savedAt
            // 同步过，前台重验的合并窗从它起算。
            lastFavoritesSyncAt = cached.savedAt
            // v35（ITEM I）：缓存渲染时也把收藏态先灌上，
            // 播放页爱心不等网络回来就有正确状态。
            FavoritesState.shared.replace(
                cached.sections.first { $0.title == "收藏歌曲" }?.allSongs ?? []
            )
        }
    }

    /// v132 立、v152 订正：账号键只认身份、不认凭证值。
    /// v132 把 credential 指纹拼进键，治了酷狗同号
    /// 网页→短信换 provider 不作废；但咪咕 pacmtoken
    /// 每次响应轮换回写会话，键随之每轮都变 → load
    /// 见键变清屏全量重拉 → 重拉又轮换令牌，自激循环
    /// （录屏计数跳变/闪加载中）。身份口径与
    /// MusicSession.identitySignature 同源（accountID +
    /// provider + server + 凭证有无），凭证值与
    /// kugouToken 值一律不进键。
    /// 真值表：
    /// | 变化 | 键 | 期望 |
    /// | 同号同 provider 仅令牌轮换 | 不变 | 不作废缓存、不清屏、不重拉 |
    /// | 同号换 provider（酷狗网页→短信） | 变 | 作废缓存重拉（v132 教训保留） |
    /// | 换号 / 退出 / 新登录 | 变 | 作废缓存重拉 |
    /// | 同号同 provider 凭证由无到有 | 变 | 能力补齐，重拉一次 |
    /// 键格式变更使旧落盘缓存一次性不匹配，冷启动
    /// 重拉一发后按新键落盘，属预期。
    static func accountKey(
        qq: MusicSession?, netease: MusicSession?,
        kugou: MusicSession?
    ) -> String {
        func slot(_ session: MusicSession?) -> String {
            session?.identitySignature ?? "-"
        }
        // v140：汽水槽内部取会话拼入（签名不变，
        // 登录/退出/换号都作废缓存重拉）。
        let soda = SessionStore.shared.session(for: .qishui)
        let kgl = SessionStore.shared.session(for: .kugouLite)
        let mg = SessionStore.shared.session(for: .migu)
        return "qq=\(slot(qq))|wy=\(slot(netease))"
            + "|kg=\(slot(kugou))|sq=\(slot(soda))"
            + "|kgl=\(slot(kgl))|mg=\(slot(mg))"
    }

    /// v152：发布去重签名——分区标题 + items/allSongs
    /// 的有序键列（收藏键 = 音源|id|来源标签|标题|歌手，
    /// 含顺序）。新旧签名相同说明用户看见的列表一模
    /// 一样，整份替换只会让 LazyVStack 行身份全换、
    /// 列表闪动，故跳过 sections 赋值、只更新诊断与
    /// 同步时间。favoriteTime/封面等不影响行内容与
    /// 顺序的元数据变化不触发重发（顺序已由键列体现）。
    private static func sectionSignature(
        _ section: RecommendationSection
    ) -> String {
        func songKey(_ song: Song) -> String {
            [song.source.rawValue, song.id,
             song.sourceLabel ?? "", song.title, song.artist]
                .joined(separator: "|")
        }
        let itemKeys = section.items.map { item -> String in
            if let song = item.song { return "s:" + songKey(song) }
            if let playlist = item.playlist {
                return "p:\(playlist.source.rawValue)|\(playlist.id)"
                    + "|\(item.title)"
            }
            return "k:\(item.keyword ?? "")|\(item.title)"
                + "|\(item.isPlaceholder)"
        }
        let allKeys = (section.allSongs ?? []).map(songKey)
        return ([section.title] + itemKeys + ["#"] + allKeys)
            .joined(separator: "\n")
    }

    private static func sectionsSignature(
        _ sections: [RecommendationSection]
    ) -> String {
        sections.map(sectionSignature).joined(separator: "\n==\n")
    }

    /// v152：收藏态有序键列比对——与 sections 去重同
    /// 口径，相同则不整份 replace FavoritesState，
    /// 免其 onChange 连带 reconcile 与整页重绘。
    private static func sameFavoriteKeys(
        _ lhs: [Song], _ rhs: [Song]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.source == $1.source && $0.id == $1.id
                && $0.sourceLabel == $1.sourceLabel
        }
    }

    /// 缓存失效入口：账号变化由 accountKey 不匹配自动处理。
    /// v38（ITEM R4）订正：v35 起 iOS 已有收藏写入口（播放页爱心），
    /// 收藏变化不再靠本方法/TTL 兜底——改由 reconcileFavorites 在
    /// 切换当下同步补丁 sections 并回写落盘缓存（见下）。
    func invalidateCache() {
        HomeFeedCacheStore.clear()
        lastRefreshAt = nil
    }

    /// v38（ITEM R4）：收藏切换后即时补丁首页「收藏歌曲」区。
    /// 此前断点：播放页爱心只改 FavoritesState（爱心态），首页
    /// 列表/英雄区计数的数据源 sections 与落盘缓存无人通知，
    /// 在聚合里收藏/取消成功（原平台已确认落库）后，首页要等
    /// 下次全量刷新（还被 10 分钟 TTL 挡）才变，冷启动更会被
    /// 落盘旧缓存复活。现在 HomeView 观察 FavoritesState.songs，
    /// 每次变化（乐观翻转与失败回滚都经它）调本方法对齐：
    /// - 删行：真收藏行（sourceLabel == nil）里键不在状态集的；
    ///   云盘行（sourceLabel != nil）不是点赞收藏，永不动。
    /// - 加行：状态集里缺的新收藏按状态集顺序（新收藏在前）
    ///   整段插到列表头部，并给 favoriteTime 补当前时间，
    ///   与合并排序口径一致。
    /// - items 预览同步重建（占位行 + 前 60 首），英雄区计数由
    ///   sections 派生、自动跟着变。
    /// - 补丁后按当前账号键回写落盘缓存，冷启动不复活旧列表。
    /// load() 发布新数据时先以新 sections 重建 FavoritesState，
    /// 随后触发的 reconcile 与新数据自洽、恒为空操作。
    func reconcileFavorites(withLikes likes: [Song]) {
        let apply = {
            guard let index = self.sections.firstIndex(
                where: { $0.title == "收藏歌曲" }
            ) else { return }
            var section = self.sections[index]
            let all = section.allSongs
                ?? section.items.compactMap { $0.song }
            let key: (Song) -> String = {
                "\($0.source.rawValue)|\($0.id)"
            }
            let stateKeys = Set(likes.map(key))
            var patched = all.filter { song in
                // v65（任务一）：待定删除的歌即使被某次发布
                // 带回分区，也要在补丁口径里剔除（与
                // FavoritesState.replace 的发布过滤同口径）。
                song.sourceLabel != nil
                    || (stateKeys.contains(key(song))
                        && !DefaultMusicSourceAPI.isQQPendingDelete(song))
            }
            let presentKeys = Set(
                patched.filter { $0.sourceLabel == nil }.map(key)
            )
            // v148：乐观收藏严格置顶——新收藏 favoriteTime
            // 一律补当前时间（不只 nil 时）并落首次见面戳，
            // 同步刷新后仍按收藏时刻排最前；本补丁删掉的
            // 行清戳，再收藏得新戳。真值表：新收藏→头部；
            // 取消→移除+清戳；已在列未变→顺序不动。
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            for song in all where song.sourceLabel == nil
                && !stateKeys.contains(key(song)) {
                DefaultMusicSourceAPI.recordOptimisticFavorite(
                    song, collected: false)
            }
            let additions = likes
                .filter { !presentKeys.contains(key($0)) }
                .map { song -> Song in
                    var song = song
                    song.favoriteTime = now
                    DefaultMusicSourceAPI.recordOptimisticFavorite(
                        song, collected: true)
                    return song
                }
            patched = additions + patched
            let changed = patched.count != all.count
                || zip(patched, all).contains { pair in
                    key(pair.0) != key(pair.1)
                        || pair.0.sourceLabel != pair.1.sourceLabel
                }
            guard changed else { return }
            section.allSongs = patched
            let placeholders = section.items.filter { $0.isPlaceholder }
            section.items = placeholders + patched.prefix(60).map {
                RecommendationItem(
                    title: $0.title, subtitle: $0.artist,
                    song: $0, keyword: nil
                )
            }
            self.sections[index] = section
            if let accountKey = self.lastAccountKey {
                HomeFeedCacheStore.save(
                    sections: self.sections,
                    diagnostic: self.lastDiagnostic ?? "",
                    accountKey: accountKey
                )
            }
        }
        if Thread.isMainThread { apply() } else {
            Task { @MainActor in apply() }
        }
    }

    /// v58：手动强制刷新入口（下拉专用，用户定：手动刷新 =
    /// 强制刷新列表）——把 load(force: true, syncSource: "手动")
    /// 包进服务持有的非托管 Task 里跑（见 manualRefreshTask
    /// 的定因注释）：抢占（在途标志挡住一切自动路的代次领取）
    /// + 不被 .refreshable 的托管取消传染，全深度拉取后必达
    /// 发布关。已有手动在途时合并到同一任务（连拉两下不叠
    /// 跑）；任务收尾清句柄，标志由 load 收尾清、本方法 await
    /// 后再兜底清一次（防任何早退路径把标志留死、挡住此后
    /// 所有自动刷新）。
    func forceManualRefresh(
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
    ) async {
        let task = await MainActor.run { () -> Task<Void, Never> in
            if let existing = manualRefreshTask {
                return existing
            }
            manualRefreshInFlight = true
            let created = Task { [weak self] in
                guard let self else { return }
                await self.load(
                    api: api, qqSession: qqSession,
                    neteaseSession: neteaseSession,

                    kugouSession: kugouSession,
                    force: true, syncSource: "手动"
                )
            }
            manualRefreshTask = created
            return created
        }
        await task.value
        // 只清自己这一程的句柄与标志：并发等待者（连拉两下
        // 合并到同一任务）的收尾、以及其后新一程手动的标志，
        // 都不许被本程的兜底清误伤。
        await MainActor.run {
            if manualRefreshTask == task {
                manualRefreshTask = nil
                manualRefreshInFlight = false
            }
        }
    }

    /// v23（工作流 D）：首页改双平台聚合——每日推荐 + 推荐歌单（上部）与
    /// 收藏歌曲（下部）都把 QQ 与网易的真实内容合并展示、逐项标来源；
    /// 某平台的内容需登录而未登录时给占位行，不造假。两平台都拿不到
    /// 任何真实内容时才退本地快捷搜索兜底（并在诊断里写明）。
    /// v28：缓存先行——内存无内容时先读落盘缓存同步渲染；缓存未过期
    /// （10 分钟）且账号键未变、非 force 时直接返回不发请求；需要刷新
    /// 时后台静默拉取、原地替换（不清空已有内容）；整页 isLoading 只在
    /// 完全没有任何内容（首装/从未成功）时才置位。force 用于下拉刷新
    /// 与登录态变化后的显式刷新。
    func load(api: MusicSourceAPI, qqSession: MusicSession?, neteaseSession: MusicSession?, kugouSession: MusicSession?, force: Bool = false, syncSource: String = "自动", retrying: Bool = false) async {
        let key = Self.accountKey(
            qq: qqSession, netease: neteaseSession, kugou: kugouSession
        )
        // v58：手动强制刷新在途 → 非手动调用一律让路返回
        // （手动自己的丢弃补跑以 syncSource == "手动" 再入，
        // 不在此挡）：自动路不再领代次顶掉手动的发布资格，
        // 手动必达（见 forceManualRefresh）。
        if syncSource != "手动" {
            let manualBusy = await MainActor.run {
                manualRefreshInFlight
            }
            if manualBusy { return }
        }
        // 1. 内存无内容 → 先读盘渲染（init 已灌过一次，这里兜底
        //    会话在 init 后才就绪的情况）。
        let memoryEmpty = await MainActor.run { sections.isEmpty }
        if memoryEmpty, let cached = HomeFeedCacheStore.load(matchingKey: key) {
            await MainActor.run {
                self.sections = cached.sections
                self.lastDiagnostic = cached.diagnostic
                self.lastAccountKey = key
                self.lastRefreshAt = cached.savedAt
            }
        }
        let state = await MainActor.run {
            (hasContent: !sections.isEmpty, lastKey: lastAccountKey,
             lastRefresh: lastRefreshAt)
        }
        // v152：账号键变（登录/退出/换号/换 provider）也
        // 不先清屏——有旧内容时保留旧列表静默刷新，新
        // 数据一到整份替换（收藏先行回调更早换收藏区，
        // 见 onLiked），整页 isLoading 只给完全无内容的
        // 首载。取舍：真换人时旧账号收藏在取数期间短暂
        // 可见（本机单用户、换号由本人操作，代价小于
        // 每次键变整页闪「加载中」）；曝光窗以取数时长
        // 为限——取数回来无真实内容时下面发布块清掉旧
        // 内容退本地兜底，不无限期挂旧账号数据。
        let accountChanged = state.lastKey != nil
            && state.lastKey != key
        // 2. 缓存仍新鲜且账号没变、非强制 → 不重拉（切后台回来走这里）。
        let fresh = state.lastRefresh.map {
            Date().timeIntervalSince($0) < Self.cacheTTL
        } ?? false
        if !force, state.hasContent, fresh, state.lastKey == key {
            // v56：缓存新鲜不重拉，但前台快轮询照常启——冷启动
            // 渲染落盘缓存直达本分支时 scenePhase 不再另发触发，
            // 轮询靠这里起步（内查前台态与收藏分区）。
            await beginFastPolling(
                api: api, qqSession: qqSession,
                neteaseSession: neteaseSession,

                kugouSession: kugouSession
            )
            // v57：缓存直达也补跑被让路的指纹触发槽刷新。
            await drainPendingSlotRefresh()
            return
        }
        // v58：压丢弃 churn——非 force 的全量 load 已有在途时
        // 直接返回（.task 初拉与 scenePhase 触发的重复全量
        // 不再互领代次、互把对方打成「弃N」；在途那份发布
        // 的就是同一份数据）。force 路（手动/重验 fallback）
        // 不受此挡：手动靠非托管+抢占必达，重验 fallback
        // 入口已自查 loadInFlight。
        if !force {
            let alreadyLoading = await MainActor.run { loadInFlight }
            if alreadyLoading { return }
        }
        // 3. 静默刷新：只有完全没内容时才亮整页加载态。
        if !state.hasContent {
            await MainActor.run { isLoading = true }
        }
        // v36（ITEM P2）：领一代号；拉取回来后只有「仍是最新一代
        // 且本任务未被取消」才允许发布——被 SwiftUI 取消的那次
        // （.task/.refreshable 取消会让整条链以「已取消」收场）
        // 结果整份丢弃，界面保留此前的好数据，绝不再出现失败墙
        // 覆盖 + 计数清零。
        let generation = await MainActor.run { () -> Int in
            loadGeneration += 1
            // v45：标记全量 load 在途，前台重验见此标记让路，
            // 不再领新一代作废本次（尤其手动下拉）的发布资格。
            loadInFlight = true
            // v46：全量 load 一发即作废在跑的短促连验整轮——
            // 它本就含收藏同步，是连验的超集。
            favoritesBurstSeries += 1
            // v58：手动领代次即抢占——置手动在途标志（直接以
            // syncSource=手动 调入时兜底；forceManualRefresh
            // 已先置位），并掐掉快轮询任务：tick 不再与手动
            // 抢跑、更不会在手动取数期间触发槽刷新叠加；轮询
            // 由本 load 收尾的 beginFastPolling 重启。
            if syncSource == "手动" {
                manualRefreshInFlight = true
                favoritesPollTask?.cancel()
                favoritesPollTask = nil
            }
            return loadGeneration
        }
        // v57：收藏先行——homeFeed 的喜欢槽先齐时经 onLiked
        // 回调先把收藏分区发出去（代际门内、非空才发），不等
        // 每日推荐/推荐歌单等慢槽；最终发布仍走下面整份路径，
        // 内容同源（assembleLikedSection 同一 results 两次组装
        // 结果一致）。回调任务先于 homeFeed 返回入队主线程，
        // 恒在本 load 的最终发布之前落地。
        let fetchHomeFeed = {
            await api.homeFeed(
                qqSession: qqSession, neteaseSession: neteaseSession,

                kugouSession: kugouSession,
                onLiked: { [weak self] section, likedDiagnostics in
                guard let self else { return }
                Task { @MainActor in
                    guard generation == self.loadGeneration,
                          !(section.allSongs ?? []).isEmpty
                    else { return }
                    // v152：收藏区签名未变不整份替换、
                    // 不重灌收藏态，只更新下方诊断/时间，
                    // 列表行身份稳定不闪。
                    if let index = self.sections.firstIndex(
                        where: { $0.title == "收藏歌曲" }
                    ) {
                        if Self.sectionSignature(
                            self.sections[index]
                        ) != Self.sectionSignature(section) {
                            self.sections[index] = section
                        }
                    } else if self.sections.isEmpty {
                        self.sections = [section]
                    } else {
                        self.sections.append(section)
                    }
                    if !Self.sameFavoriteKeys(
                        FavoritesState.shared.songs,
                        section.allSongs ?? []
                    ) {
                        FavoritesState.shared.replace(
                            section.allSongs ?? []
                        )
                    }
                    var diagnostic = Self.mergingLikedDiagnostics(
                        previous: self.lastDiagnostic,
                        liked: likedDiagnostics
                    )
                    diagnostic = Self.stampingFavoritesSync(
                        into: diagnostic, at: Date(), source: syncSource
                    )
                    diagnostic = Self.stampingLastCheck(
                        into: diagnostic, at: Date()
                    )
                    self.lastDiagnostic = diagnostic
                    self.lastFavoritesSyncAt = Date()
                }
                }
            )
        }
        // v59（任务四）：手动路把 homeFeed 包进 forceFreshDiss
        // 绑定——交集裁剪的 DissInfo 基准必须本程现拉、绝不
        // 读 60 秒缓存（见 DefaultMusicSourceAPI.forceFreshDiss）。
        let result: (sections: [RecommendationSection],
                     diagnostic: String,
                     slotStatus: [String: LikedSlotStatus])
        if syncSource == "手动" {
            result = await DefaultMusicSourceAPI.$forceFreshDiss
                .withValue(true) { await fetchHomeFeed() }
        } else {
            result = await fetchHomeFeed()
        }
        let mayPublish = await MainActor.run {
            generation == loadGeneration
        }
        guard mayPublish, !Task.isCancelled else {
            // v57：丢弃必留痕（v56 楔住实证：手动下拉的结果被
            // 静默丢弃、页脚逐字不变，用户无从判读）——计数 +1
            // 盖「弃N」；手动刷新另盖「手动未达 + 原因」；被新
            // 一代取代且此刻已无人接管在途时，手动刷新补跑一
            // 次（retrying 封顶），保证手动必达。
            let superseded = !mayPublish
            let shouldRetry = await MainActor.run { () -> Bool in
                loadDiscardCount += 1
                var diagnostic = Self.stampingDiscard(
                    into: self.lastDiagnostic ?? "",
                    count: loadDiscardCount
                )
                if syncSource == "手动" {
                    diagnostic = Self.stampingManualMiss(
                        into: diagnostic, at: Date(),
                        reason: superseded ? "被新加载接管" : "任务取消"
                    )
                }
                self.lastDiagnostic = diagnostic
                if mayPublish {
                    // 仍是最新一代但任务被取消：只收加载态。
                    self.isLoading = false
                }
                // v45：在途标记按代次清除——被更新一代顶替时
                // 标记归后来者所有，本代不误清；仍是最新一代
                // 则由本代清。
                if loadGeneration == generation {
                    loadInFlight = false
                }
                // v58：手动这一程已收场（被取代/被取消），
                // 手动在途标志随之清——不留死标志挡住此后的
                // 自动刷新；若走补跑，递归 load 领代次时再置位。
                if syncSource == "手动" {
                    manualRefreshInFlight = false
                }
                return syncSource == "手动" && superseded
                    && !retrying && !loadInFlight
            }
            if shouldRetry {
                await load(
                    api: api, qqSession: qqSession,
                    neteaseSession: neteaseSession,

                    kugouSession: kugouSession,
                    force: true, syncSource: "手动", retrying: true
                )
            }
            return
        }
        let hasRealContent = result.sections.contains { section in
            section.items.contains { $0.song != nil || $0.playlist != nil }
        }
        await MainActor.run {
            if hasRealContent {
                // v152：发布去重——键集+顺序未变不整份
                // 替换（行身份稳定），诊断/时间/落盘照常
                // 更新（落盘用现 sections，内容等价）。
                let sectionsChanged = Self.sectionsSignature(
                    self.sections
                ) != Self.sectionsSignature(result.sections)
                if sectionsChanged {
                    self.sections = result.sections
                }
                // v44：诊断盖「收藏同步 HH:mm:ss 自动/手动」戳，
                // 用户截图可自证这份列表是哪一秒、由自动重验还是
                // 手动下拉同步的（落盘也存带戳版）。
                // v57：整份替换会冲掉「弃N」段，发布时按当前累计
                // 计数补盖回来，丢弃史不因一次成功而消失。
                var stampedDiagnostic = Self.stampingFavoritesSync(
                    into: result.diagnostic, at: Date(), source: syncSource
                )
                if loadDiscardCount > 0 {
                    stampedDiagnostic = Self.stampingDiscard(
                        into: stampedDiagnostic,
                        count: loadDiscardCount
                    )
                }
                self.lastDiagnostic = stampedDiagnostic
                // v43（ITEM W2）：全量加载发布真实内容即一次完整
                // 的收藏同步，前台重验的合并窗从此刻起算。
                self.lastFavoritesSyncAt = Date()
                // v35（ITEM I）：合并收藏同步进共享收藏态，
                // 播放页爱心据此显示/翻转。v152：键列未变
                // 不整份 replace，免连带重绘。
                let newLikes = result.sections.first {
                    $0.title == "收藏歌曲"
                }?.allSongs ?? []
                if !Self.sameFavoriteKeys(
                    FavoritesState.shared.songs, newLikes
                ) {
                    FavoritesState.shared.replace(newLikes)
                }
                // 只有真实内容才落盘（本地兜底不进缓存，免得把
                // 快捷搜索当数据缓存下来）。
                HomeFeedCacheStore.save(
                    sections: self.sections,
                    diagnostic: self.lastDiagnostic ?? result.diagnostic,
                    accountKey: key
                )
            } else if !state.hasContent || accountChanged {
                // v152：无内容首载、或已换账号却拉不到新
                // 数据——清掉旧账号内容退本地兜底，旧收藏
                // 曝光窗到此为止（见上方取舍注释）。
                self.sections = Self.localFallback(source: .qq)
                self.lastDiagnostic = result.diagnostic
                    + "；暂无可展示内容，已显示本地快捷搜索"
            } else {
                // 有旧内容时刷新失败/无内容：保留旧内容只更新诊断，
                // 不拿兜底覆盖用户正在看的列表。
                self.lastDiagnostic = result.diagnostic
            }
            self.lastAccountKey = key
            self.lastRefreshAt = Date()
            self.isLoading = false
            // v45：本代收尾清全量 load 在途标记（仍是最新一代
            // 才清，防与刚启动的下一代交错时误清它的标记）。
            if self.loadGeneration == generation {
                self.loadInFlight = false
                // v58：手动在途标志同条件清（手动这一程已
                // 发布/保留旧内容收尾）；万一本代已被顶替，
                // forceManualRefresh 收尾有按句柄兜底清。
                if syncSource == "手动" {
                    self.manualRefreshInFlight = false
                }
            }
        }
        // v59（任务一）：发布后收敛对账——本程实拉与权威对

        // 手动强制刷新同样享受（主发布必达，收敛是发布后
        // 的补对齐，不挡主路）。
        await noteConvergence(
            status: result.slotStatus, api: api,
            qqSession: qqSession, neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        // v56：全量 load 收尾启前台快轮询（发布成功与保留旧
        // 内容两路都启；内查前台态与收藏分区，无分区不启）。
        await beginFastPolling(
            api: api, qqSession: qqSession,
            neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        // v57：load 在途期间被让路的指纹触发槽刷新在此补跑。
        await drainPendingSlotRefresh()
    }

    /// 原平台改了收藏，切回聚合时首页 10 分钟 TTL 不再把旧列表
    /// 钉死：绕过 TTL 只重拉三平台喜欢槽（MusicSourceAPI
    /// .likedOnlyFeed），只替换「收藏歌曲」分区，并按 load() 的
    /// 发布顺序同步 FavoritesState（随后 HomeView 的 onChange
    /// 触发 reconcile，与新分区自洽、恒为空操作，R4 口径不变）
    /// 与落盘缓存；其余分区与整页加载态一概不动。
    /// 失败口径：槽内回退上次好数据；任一已登录槽失败且无上次
    /// 好数据时整份不发布，保持现状、绝不清空。尚无内容、没有
    /// 「收藏歌曲」分区（只有本地兜底）或账号键已变时转全量
    /// load(force: true)——账号变化本就该整页换新。
    /// 触发点：HomeView 的 scenePhase 回到 .active、以及切回首页
    /// 标签（isActiveTab 变 true）。v43 两路都过 60 秒新鲜度闸，
    /// 实测把「取消后立刻切回」的那一次挡在门外（用户 18:08
    /// 澄清：新数目是他手动下拉拉的，自动重验没落地）；v44 改
    /// 每次触发都重验，仅合并窗防两路同刻重复请求（v44 为 5 秒，
    /// v45 按用户指定缩到 1 秒）。
    /// v45 让路：全量 load 在途时直接返回——全量 load 含收藏同步、
    /// 是重验的超集，且重验领新一代会作废在途 load 的发布资格
    /// （v44 实测手动下拉被 15 秒兜底重验顶掉、戳来源不属实）。
    /// v46 传播兜底改短促连验（取代 v44 的 15 秒单发兜底——

    /// 才更新，用户判「无法即时同步」）：本次发布后收藏键集
    /// 与取数前完全一致（无法区分「真没变」与「平台增删还没
    /// 传播到列表接口」）时，按 +3s/+8s/+15s/+30s/+60s 再
    /// 各验一发（burstStep 0→1→…→5，步间延迟 3/5/7/15/30
    /// 秒，累计最多 5 发），任一发键集变化即停。连验步携带轮次令牌
    /// burstSeries：期间发生全量 load 或新的前台触发，令牌
    /// 作废、旧连验整轮终止；连验步醒来见 load 在途同样在
    /// 让路处终止本轮（不续排）。
    /// v47 心跳追验：阶梯走完（burstStep 到延迟表长）键集仍未
    /// 变时转入心跳阶段——burstStep 停在表长、每 30 秒再验一
    /// 发（heartbeatStartedAt 记心跳阶段起点，最长追 5 分钟）。
    /// 心跳步入口先查 applicationState，非 .active 即整轮终止
    /// （退后台必停）；其余停机条件与连验同（键集变 / 令牌作废
    /// / load 让路 / 到点）。另：每发取数完成（不论是否发布、
    /// 键集是否变化）都刷新诊断里的「最近校验」时间，用户能
    /// 看见它在追、不是死了。
    /// v56 订正：持续追赶机制整体换代——v46 阶梯与 v47 心跳
    /// 的续排已删，本函数只负责「一发全量重验 + 发布」，发布
    /// 与否都在收尾启前台指纹快轮询（beginFastPolling）：前台
    /// 每 2 秒比对三槽指纹、变了立刻槽刷新，没变静默
    /// （v152 撤销 30 秒无条件全量兜底）。用户 10:31
    /// 要求压缩到 2 秒、设备实测旧心跳
    /// 节奏下网易约 10 秒才更新。本函数的 burstStep /
    /// burstSeries / heartbeatStartedAt 形参自此只剩入口令牌
    /// 兼容（恒以默认值进入），无人再排后继步。
    func revalidateFavoritesIfStale(
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?,
        burstStep: Int = 0, burstSeries: Int = 0,
        heartbeatStartedAt: Date? = nil
    ) async {
        let key = Self.accountKey(
            qq: qqSession, netease: neteaseSession, kugou: kugouSession
        )
        let state = await MainActor.run {
            // v46：前台触发（burstStep=0）领新连验令牌，正在跑的
            // 旧轮连验随之作废；连验步核对所携令牌是否仍现行。
            let series: Int
            let alive: Bool
            if burstStep == 0 {
                favoritesBurstSeries += 1
                series = favoritesBurstSeries
                alive = true
            } else {
                series = burstSeries
                alive = burstSeries == favoritesBurstSeries
            }
            return (hasFavorites: sections.contains { $0.title == "收藏歌曲" },
             lastKey: lastAccountKey,
             lastSync: lastFavoritesSyncAt ?? lastRefreshAt,
             inFlight: favoritesRevalidationInFlight,
             loadInFlight: loadInFlight,
             burstSeries: series,
             burstAlive: alive,
             appActive: UIApplication.shared.applicationState == .active,
             preKeys: Set(
                 (sections.first { $0.title == "收藏歌曲" }?.allSongs ?? [])
                     .filter { $0.sourceLabel == nil }
                     .map { "\($0.source.rawValue)|\($0.id)" }
             ))
        }
        // v46：连验步令牌已作废（期间有全量 load 或新的前台
        // 触发）→ 整轮终止；尤其不得走下面 fallback 的全量 load。
        if !state.burstAlive { return }
        // v47：心跳步（heartbeatStartedAt 非空）醒来时 App 已
        // 不在前台 → 整轮终止，不再续排——退后台必停。睡眠期
        // 间回过前台的情形由 scenePhase 的新一轮前台触发领新
        // 令牌、本步会在上面令牌关先死，不会双跑。
        if heartbeatStartedAt != nil, !state.appActive { return }
        // v45：全量 load 在途 → 让路。它发布时即完成一次收藏同步
        // 并按其来源（手动下拉/自动）盖戳；此处若领新一代，只会
        // 把它的发布资格作废、再由本重验盖「自动」戳——正是 v44
        // 实测「手动刷新显示自动时间」的成因。fallback 的全量
        // load 同理不必再发，在途那份会处理账号键与收藏分区。
        if state.loadInFlight { return }
        guard state.hasFavorites, state.lastKey == key else {
            await load(api: api, qqSession: qqSession,
                       neteaseSession: neteaseSession,

                       kugouSession: kugouSession, force: true)
            return
        }
        if state.inFlight { return }
        if let lastSync = state.lastSync,
           Date().timeIntervalSince(lastSync)
               < Self.favoritesRevalidateThreshold {
            return
        }
        // 云盘快照：商店已加载用商店（云盘页刷新也会更新它，
        // 是最新的一份）；本会话还没加载过则从当前分区里取带
        // sourceLabel 的云盘行——那正是上次好数据中的云盘集合，
        // 不重拉也不丢（v57 抽为 currentCloudSnapshot 共用）。
        let cloudSnapshot = await currentCloudSnapshot()
        // 与 load() 共用代次闸：重验领新一代，在途的全量加载
        // 结果不得再覆盖这份更新的收藏；反之亦然。
        // v57（楔住修复）：领代次与 load 在途核对必须在同一
        // MainActor 临界区——v56 只在入口快照里查一次
        // loadInFlight，之后隔着云盘快照等 await 才 +1：手动
        // load 若在窗口内启动（它领代次时 loadInFlight 刚置
        // 位），会被这里的 +1 静默顶掉发布资格，页脚无痕
        // （2026-11-30 11:35 实证手动下拉无戳、探针逐字不变）。
        // 现原子核对：在途就让路收尾、不领代次、不置在途标记。
        let generation = await MainActor.run { () -> Int? in
            // v58：手动强制刷新在途 → 不领代次（手动标志先于
            // 其 loadInFlight 置位，堵住快照后的窗口）。
            guard !loadInFlight, !favoritesRevalidationInFlight,
                  !manualRefreshInFlight
            else { return nil }
            favoritesRevalidationInFlight = true
            loadGeneration += 1
            return loadGeneration
        }
        guard let generation else { return }
        let result = await api.likedOnlyFeed(
            qqSession: qqSession, neteaseSession: neteaseSession,

            kugouSession: kugouSession, cloudSongs: cloudSnapshot
        )
        let outcome = await MainActor.run {
            () -> (published: Bool, keysUnchanged: Bool) in
            favoritesRevalidationInFlight = false
            guard generation == self.loadGeneration,
                  !Task.isCancelled,
                  result.anySuccess,
                  let index = self.sections.firstIndex(
                      where: { $0.title == "收藏歌曲" }
                  ) else { return (published: false, keysUnchanged: false) }
            // v152：签名未变不整份替换/不重灌收藏态，
            // 只更新诊断与同步时间（发布去重同 load）。
            if Self.sectionSignature(self.sections[index])
                != Self.sectionSignature(result.section) {
                self.sections[index] = result.section
            }
            if !Self.sameFavoriteKeys(
                FavoritesState.shared.songs,
                result.section.allSongs ?? []
            ) {
                FavoritesState.shared.replace(
                    result.section.allSongs ?? []
                )
            }
            // v44：合并新喜欢段后盖「收藏同步 HH:mm:ss 自动」戳。
            self.lastDiagnostic = Self.stampingFavoritesSync(
                into: Self.mergingLikedDiagnostics(
                    previous: self.lastDiagnostic,
                    liked: result.likedDiagnostics
                ),
                at: Date(), source: "自动"
            )
            self.lastFavoritesSyncAt = Date()
            // v47：本发校验完成时间一并盖进诊断（落盘版也带），
            // 与「收藏同步」戳并列——键集没变时同步戳也会更新，
            // 但全槽失败等未发布情形靠下面 outcome.published
            // 为假的补盖，两路合起来保证每发取数都留时间。
            self.lastDiagnostic = Self.stampingLastCheck(
                into: self.lastDiagnostic ?? "", at: Date()
            )
            HomeFeedCacheStore.save(
                sections: self.sections,
                diagnostic: self.lastDiagnostic ?? "",
                accountKey: key
            )
            // v46 连验判据：发布后的真收藏键集与取数前一模
            // 一样 → 分不清「真没变」与「平台还没传播」，值得
            // 按阶梯再验下一发；键集已变说明传播已落地，停。
            let postKeys = Set(
                (result.section.allSongs ?? [])
                    .filter { $0.sourceLabel == nil }
                    .map { "\($0.source.rawValue)|\($0.id)" }
            )
            return (published: true,
                    keysUnchanged: postKeys == state.preKeys)
        }
        // v47：取数完成但未发布（全槽失败 / 被新一代取代 /
        // 被取消）→ 发布块没盖成「最近校验」，在此补盖——每发
        // 真正打过网络的重验都在诊断里留完成时间。未发布即
        // 不续排（与 v46 同口径：连验只在成功发布且键集未变
        // 时继续）。
        if !outcome.published {
            await MainActor.run {
                self.lastDiagnostic = Self.stampingLastCheck(
                    into: self.lastDiagnostic ?? "", at: Date()
                )
            }
            // v56：未发布（全槽失败/被取代）也启快轮询——指纹
            // 调用比全量轻，网络恢复或传播落地后能第一时间
            // 探到变化再触发全量，不必干等下一次前台触发。
            await beginFastPolling(
                api: api, qqSession: qqSession,
                neteaseSession: neteaseSession,

                kugouSession: kugouSession
            )
            await drainPendingSlotRefresh()
            return
        }
        // v59（任务一）：全量重验发布后同样做收敛对账。
        await noteConvergence(
            status: result.slotStatus, api: api,
            qqSession: qqSession, neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        // v56：持续追赶改由指纹快轮询承担（见 beginFastPolling
        // / fastPollTick）——v46 阶梯与 v47 心跳的续排整段删除：
        // 本次发布后键集变没变不再决定是否续追，前台轮询每
        // 2 秒比对指纹、变了立刻槽刷新，没变静默不发布
        // （v152 撤销 30 秒兜底）。outcome.keysUnchanged
        // 自此只作发布块的历史判据保留计算、不再驱动排程。
        // v57：发布成功后用刚取回的新指纹重建轮询基线（基线
        // 代表「已发布数据对应的指纹」，不再是触发前那一瞬
        // 的快照），防取数期间传播继续推进造成基线错位。
        await rebuildPollBaseline(
            api: api, qqSession: qqSession,
            neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        await beginFastPolling(
            api: api, qqSession: qqSession,
            neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        await drainPendingSlotRefresh()
    }

    /// v57：云盘快照（全量重验与分平台槽刷新共用，口径与
    /// v43 起重验内联版一致）：商店已加载用商店（云盘页刷新
    /// 也会更新它，是最新的一份）；本会话还没加载过则从当前
    /// 收藏分区里取带 sourceLabel 的云盘行——那正是上次好
    /// 数据中的云盘集合，不重拉也不丢。
    private func currentCloudSnapshot() async -> [Song] {
        await MainActor.run {
            if NeteaseCloudStore.shared.loaded {
                return NeteaseCloudStore.shared.songs
            }
            guard let section = sections.first(
                where: { $0.title == "收藏歌曲" }
            ) else { return [] }
            return (section.allSongs
                ?? section.items.compactMap { $0.song })
                .filter { $0.sourceLabel != nil }
        }
    }

    /// v57：把已发布收藏分区按平台拆成列（单槽刷新时未拉
    /// 槽的 carried 来源）：QQ 列、网易 liked 列（sourceLabel

    private static func decomposeFavorites(
        _ section: RecommendationSection?
    ) -> [String: [Song]] {
        let songs = section?.allSongs
            ?? section?.items.compactMap { $0.song } ?? []
        return [
            "qq": songs.filter { $0.source == .qq },
            "ne": songs.filter {
                $0.source == .netease && $0.sourceLabel == nil
            },
            "kg": songs.filter { $0.source == .kugou },
            "sq": songs.filter { $0.source == .qishui },
            "kgl": songs.filter { $0.source == .kugouLite },
            "mg": songs.filter { $0.source == .migu },
        ]
    }

    private static func slotDisplayName(_ slot: String) -> String {
        switch slot {
        case "qq": return "QQ"
        case "ne": return "网易"
        case "kg": return "酷狗"
        case "sq": return "汽水"
        case "kgl": return "酷狗概念版"
        case "mg": return "咪咕"
        default: return slot
        }
    }

    /// v57：分平台收藏刷新（指纹触发专用）——只拉 slots 里
    /// 平台的喜欢槽，其余平台用当前已发布分区拆出的列原样
    /// 组装（likedOnlyFeed 的 onlySlot/carried），逐槽拉到
    /// 即发布（与全量 load/重验同一把代际门），不等其他平台

    /// 重验同口径：无收藏分区/账号键变 → 不处理（那是全量
    /// load 的事）；在途/合并窗（1 秒）→ 跳过（基线未动、
    /// 下 tick 重检，不静默丢）。每槽结果盖「快刷 平台
    /// HH:mm:ss ✓N/✗」进页脚，触发有无、成没成下一张截图
    /// 直接判读。发布过任一槽后按刷新后实测重建轮询基线。
    /// 返回实际发布的槽集合与本程各槽的收敛对账（v59）。
    @discardableResult
    func revalidateFavoritesSlots(
        _ slots: [String],
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
    ) async -> (published: Set<String>,
                status: [String: LikedSlotStatus]) {
        let ordered = ["qq", "ne", "kg", "sq", "kgl", "mg"]
            .filter { slots.contains($0) }
        guard !ordered.isEmpty else { return ([], [:]) }
        let key = Self.accountKey(
            qq: qqSession, netease: neteaseSession,
            kugou: kugouSession
        )
        let state = await MainActor.run {
            (hasFavorites: sections.contains { $0.title == "收藏歌曲" },
             lastKey: lastAccountKey,
             lastSync: lastFavoritesSyncAt ?? lastRefreshAt,
             inFlight: favoritesRevalidationInFlight,
             loadInFlight: loadInFlight)
        }
        guard state.hasFavorites, state.lastKey == key,
              !state.inFlight, !state.loadInFlight
        else { return ([], [:]) }
        if let lastSync = state.lastSync,
           Date().timeIntervalSince(lastSync)
               < Self.favoritesRevalidateThreshold {
            return ([], [:])
        }
        // 领代次与在途核对同一临界区（同全量重验的 v57 原子
        // 领代次）：在途就收尾，绝不顶掉手动 load 的代次。
        // v58：手动强制刷新在途同样让路——手动标志在手动
        // load 领代次之前就已置位，快照里的 loadInFlight 还
        // 没来得及变，靠 claim 临界区里再核手动标志堵窗口。
        let generation = await MainActor.run { () -> Int? in
            guard !loadInFlight, !favoritesRevalidationInFlight,
                  !manualRefreshInFlight
            else { return nil }
            favoritesRevalidationInFlight = true
            favoritesBurstSeries += 1
            loadGeneration += 1
            return loadGeneration
        }
        guard let generation else { return ([], [:]) }
        let cloudSnapshot = await currentCloudSnapshot()
        var carried = await MainActor.run {
            Self.decomposeFavorites(
                sections.first { $0.title == "收藏歌曲" }
            )
        }
        var published: Set<String> = []
        // v59：本程各槽的收敛对账（likedOnlyFeed 回带，只含
        // 真拉到的槽），收尾触发收敛 + 返回给收敛循环判停。
        var statusMap: [String: LikedSlotStatus] = [:]
        for slot in ordered {
            let sessionMissing = (slot == "qq" && qqSession == nil)
                || (slot == "ne" && neteaseSession == nil)
                || (slot == "kg" && kugouSession == nil)
                || (slot == "sq" && SessionStore.shared
                    .session(for: .qishui) == nil)
                || (slot == "kgl" && SessionStore.shared
                    .session(for: .kugouLite) == nil)
                || (slot == "mg" && SessionStore.shared
                    .session(for: .migu) == nil)
            if sessionMissing { continue }
            let result = await api.likedOnlyFeed(
                qqSession: qqSession, neteaseSession: neteaseSession,

                kugouSession: kugouSession,
                cloudSongs: cloudSnapshot,
                onlySlot: slot, carried: carried
            )
            if let slotStatus = result.slotStatus[slot] {
                statusMap[slot] = slotStatus
            }
            let slotName = Self.slotDisplayName(slot)
            let didPublish = await MainActor.run { () -> Bool in
                guard generation == self.loadGeneration,
                      !Task.isCancelled,
                      result.anySuccess,
                      let index = self.sections.firstIndex(
                          where: { $0.title == "收藏歌曲" }
                      ) else { return false }
                // v152：签名未变不整份替换/不重灌收藏态，
                // 只更新诊断与同步时间（发布去重同 load）；
                // didPublish 仍为真，基线重建照常。
                if Self.sectionSignature(self.sections[index])
                    != Self.sectionSignature(result.section) {
                    self.sections[index] = result.section
                }
                if !Self.sameFavoriteKeys(
                    FavoritesState.shared.songs,
                    result.section.allSongs ?? []
                ) {
                    FavoritesState.shared.replace(
                        result.section.allSongs ?? []
                    )
                }
                var diagnostic = Self.mergingLikedDiagnostics(
                    previous: self.lastDiagnostic,
                    liked: result.likedDiagnostics
                )
                diagnostic = Self.stampingFavoritesSync(
                    into: diagnostic, at: Date(),
                    source: "自动·\(slotName)"
                )
                diagnostic = Self.stampingLastCheck(
                    into: diagnostic, at: Date()
                )
                let count = (result.section.allSongs ?? [])
                    .filter { song in
                        switch slot {
                        case "qq":
                            return song.source == .qq
                        case "ne":
                            return song.source == .netease
                                && song.sourceLabel == nil
                        case "kg":
                            return song.source == .kugou
                        case "sq":
                            return song.source == .qishui
                        case "kgl":
                            return song.source == .kugouLite
                        case "mg":
                            return song.source == .migu
                        default:
                            return false
                        }
                    }.count
                diagnostic = Self.stampingSlotMark(
                    into: diagnostic, slot: slot, at: Date(),
                    result: "✓\(count)"
                )
                self.lastDiagnostic = diagnostic
                self.lastFavoritesSyncAt = Date()
                HomeFeedCacheStore.save(
                    sections: self.sections,
                    diagnostic: diagnostic,
                    accountKey: key
                )
                return true
            }
            if didPublish {
                published.insert(slot)
                carried = Self.decomposeFavorites(result.section)
            } else {
                // 被新一代取代/任务取消 → 整轮停（新一代自会
                // 处理）；只是该槽取数失败 → 盖 ✗ 后继续下一槽
                // （各槽独立成败，不再全有全无）。
                let superseded = await MainActor.run {
                    generation != self.loadGeneration
                }
                if superseded || Task.isCancelled { break }
                await MainActor.run {
                    self.lastDiagnostic = Self.stampingSlotMark(
                        into: self.lastDiagnostic ?? "",
                        slot: slot, at: Date(), result: "✗"
                    )
                }
            }
        }
        await MainActor.run {
            favoritesRevalidationInFlight = false
        }
        if published.isEmpty {
            // 未发布也留校验时间（同全量重验未发布分支口径）。
            await MainActor.run {
                self.lastDiagnostic = Self.stampingLastCheck(
                    into: self.lastDiagnostic ?? "", at: Date()
                )
            }
        } else {
            await rebuildPollBaseline(
                api: api, qqSession: qqSession,
                neteaseSession: neteaseSession,

                kugouSession: kugouSession
            )
        }
        await beginFastPolling(
            api: api, qqSession: qqSession,
            neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        // v59（任务一）：槽刷新后同样对账触发收敛——收敛循环
        // 自己调本函数时其槽已在册，noteConvergence 不会叠启
        // 第二条同槽循环（循环靠返回值判停）。
        await noteConvergence(
            status: statusMap, api: api, qqSession: qqSession,
            neteaseSession: neteaseSession,

            kugouSession: kugouSession
        )
        return (published, statusMap)
    }

    /// v59（任务一）：发布后收敛对账入口——load / 全量重验 /
    /// 分槽刷新每次发布后调用，按各槽对账决定是否启收敛循环：
    /// - QQ/网易：authority 在手且实拉 ≠ 权威 → 启该槽收敛
    ///   （已在跑的不叠启，跑着的循环每轮自取新鲜对账判停）。

    ///   首次发布只记基线（与快轮询基线同口径）。列表计数

    /// 状态变更全在 MainActor 临界区内，启任务不阻塞调用方。
    private func noteConvergence(
        status: [String: LikedSlotStatus],
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
    ) async {
        guard !status.isEmpty else { return }
        let starts: [(slot: String, initial: LikedSlotStatus)] =
            await MainActor.run { () -> [(String, LikedSlotStatus)] in
                var out: [(String, LikedSlotStatus)] = []
                for slot in ["qq", "ne", "kg", "sq", "kgl", "mg"] {
                    guard let slotStatus = status[slot] else {
                        continue
                    }
                    guard let authority = slotStatus.authority,
                          authority != slotStatus.fetched,
                          convergenceTasks[slot] == nil
                    else { continue }
                    out.append((slot, slotStatus))

                }
                return out.map { (slot: $0.0, initial: $0.1) }
            }
        for start in starts {
            let token = await MainActor.run { () -> Int in
                let next = (convergenceTokens[start.slot] ?? 0) + 1
                convergenceTokens[start.slot] = next
                return next
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.convergenceLoop(
                    slot: start.slot, token: token, api: api,
                    qqSession: qqSession,
                    neteaseSession: neteaseSession,

                    kugouSession: kugouSession,
                    initial: start.initial
                )
            }
            await MainActor.run {
                // 令牌已核对一致才登记（防与并发新触发交错时
                // 把后来者的任务覆盖掉）。
                if convergenceTokens[start.slot] == token {
                    convergenceTasks[start.slot] = task
                } else {
                    task.cancel()
                }
            }
        }
    }

    /// v59（任务一）：单槽收敛循环——经既有分槽刷新路径
    /// （revalidateFavoritesSlots）周期重拉该槽并发布，直到
    /// 对上账或预算耗尽：
    /// - QQ/网易：约 2 秒一发、预算约 30 秒；终止 = 实拉 ==
    ///   权威。治「取消收藏后服务端分步传播、单发刷新拉到
    ///   旧形态」的 10–20 秒尾巴（交集裁剪先行、收敛兜底）。

    ///   续两次与上轮相同（列表计数不可靠、不看计数）。
    ///   触发前置是 noteConvergence 探到 ID 集刚变化——服务
    ///   端分钟级分步传播（5→6 已证）靠这条长窗追平。
    /// 打断：令牌过期（新触发/新一程接管）、任务取消、退
    /// 后台、全量/手动 load 在途、代次被他人领取——任一出
    /// 现即停（让位的新一代发布后会重新对账、需要时再启）。
    /// 预算耗尽仍未对上：页脚盖「收敛 平台 未收敛 权威N

    private func convergenceLoop(
        slot: String, token: Int,
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?,
        initial: LikedSlotStatus
    ) async {
        let interval: UInt64 = 2
        let budget: TimeInterval = 30
        let startedAt = Date()
        var lastStatus = initial
        var converged = false
        var yielded = false
        while Date().timeIntervalSince(startedAt) < budget {
            try? await Task.sleep(
                nanoseconds: interval * 1_000_000_000
            )
            if Task.isCancelled { yielded = true; break }
            // 轮前核对：令牌/前台/账号键/无全量在途，任一不
            // 满足即让位收尾（新一代自会重新对账）。
            let proceed = await MainActor.run { () -> Bool in
                convergenceTokens[slot] == token
                    && UIApplication.shared.applicationState
                        == .active
                    && lastAccountKey == Self.accountKey(
                        qq: qqSession, netease: neteaseSession,
                        kugou: kugouSession
                    )
                    && !loadInFlight && !manualRefreshInFlight
            }
            guard proceed else { yielded = true; break }
            let generationBefore = await MainActor.run {
                loadGeneration
            }
            let round = await revalidateFavoritesSlots(
                [slot], api: api, qqSession: qqSession,
                neteaseSession: neteaseSession,

                kugouSession: kugouSession
            )
            // 代次被他人领取（+1 是本轮自己领的）→ 让位停。
            let generationAfter = await MainActor.run {
                loadGeneration
            }
            if generationAfter != generationBefore,
               generationAfter != generationBefore + 1 {
                yielded = true
                break
            }
            guard let status = round.status[slot] else {
                // 本轮没拉到（让路/失败）：有全量/手动在途就
                // 停，否则预算内继续等下一轮。
                let busy = await MainActor.run {
                    loadInFlight || manualRefreshInFlight
                }
                if busy { yielded = true; break }
                continue
            }
            lastStatus = status
            guard let authority = status.authority else {
                yielded = true
                break
            }
            if status.fetched == authority {
                converged = true
                break
            }
        }
        await MainActor.run {
            // 只清自己这一程的注册（后来者已接管的不动）。
            if convergenceTokens[slot] == token {
                convergenceTasks[slot] = nil
            }
            if converged {
                self.lastDiagnostic = Self.stampingConvergence(
                    into: self.lastDiagnostic ?? "",
                    slot: slot, text: nil
                )
            } else if !yielded {
                // 预算耗尽仍未对上：如实盖戳（判读：权威与实

                let text: String
                if let authority = lastStatus.authority {
                    text = "未收敛 权威\(authority)"
                        + " 拉到\(lastStatus.fetched)"
                } else {
                    text = "未收敛 拉到\(lastStatus.fetched)"
                }
                self.lastDiagnostic = Self.stampingConvergence(
                    into: self.lastDiagnostic ?? "",
                    slot: slot, text: text
                )
            }
        }
    }

    /// v57：补跑被让路的指纹触发槽刷新——load / 全量重验
    /// 收尾调用。前置：队列非空、轮询上下文仍现行（账号键
    /// 未变）、前台 active、无 load/重验在途；任一不满足就
    /// 留队，等下一次收尾或下个 tick（基线未采纳、变化仍
    /// 可重检，双保险不丢）。
    private func drainPendingSlotRefresh() async {
        let work = await MainActor.run {
            () -> (slots: [String], api: MusicSourceAPI,
                   qq: MusicSession?, netease: MusicSession?,
                   kugou: MusicSession?)? in
            guard !favoritesPollPendingSlots.isEmpty,
                  let context = favoritesPollContext,
                  context.key == lastAccountKey,
                  !loadInFlight, !favoritesRevalidationInFlight,
                  UIApplication.shared.applicationState == .active
            else { return nil }
            let slots = ["qq", "ne", "kg", "sq", "kgl", "mg"]
                .filter { favoritesPollPendingSlots.contains($0) }
            favoritesPollPendingSlots = []
            return (slots, context.api, context.qq,
                    context.netease, context.kugou)
        }
        guard let work else { return }
        _ = await revalidateFavoritesSlots(
            work.slots, api: work.api, qqSession: work.qq,
            neteaseSession: work.netease,

            kugouSession: work.kugou
        )
    }

    /// v57：按刷新后的实测指纹重建轮询基线——发布成功后调：
    /// 重新取三槽指纹、返回到的槽整份采纳为新基线（取不到
    /// 的槽保留旧值）。基线自此代表「已发布数据对应的服务
    /// 端现状」，不再停在触发前那一瞬的快照上（取数期间传
    /// 播继续推进也不会让基线错位）。
    private func rebuildPollBaseline(
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
    ) async {
        let fresh = await api.favoritesFingerprints(
            qqSession: qqSession, neteaseSession: neteaseSession,
            kugouSession: kugouSession
        )
        guard !fresh.isEmpty else { return }
        let key = Self.accountKey(
            qq: qqSession, netease: neteaseSession,
            kugou: kugouSession
        )
        await MainActor.run {
            guard favoritesPollContext?.key == key,
                  lastAccountKey == key else { return }
            for (slot, fingerprint) in fresh {
                favoritesPollBaseline[slot] = fingerprint
            }
        }
    }

    /// v56：启动/刷新指纹快轮询——回前台全量重验（现行行为）
    /// 之后由 load() 与 revalidateFavoritesIfStale 在收尾时
    /// 调用。真启条件：App 在前台 active 且已有「收藏歌曲」
    /// 分区（无分区时全量 load 才是正事，轮询无从比对）。
    /// 启动即换代：旧轮询任务先 cancel（其循环一步内退出），
    /// 上下文换成本次的 api/会话快照；账号键与旧上下文一致
    /// 时基线保留（刚发布完的那一发与基线之间的微小窗口不
    /// 至于漏检——指纹与基线不同只会多触发一发全量），键变
    /// 则基线整份重置、第一 tick 重新采纳。
    private func beginFastPolling(
        api: MusicSourceAPI, qqSession: MusicSession?,
        neteaseSession: MusicSession?, kugouSession: MusicSession?
    ) async {
        await MainActor.run {
            guard UIApplication.shared.applicationState == .active,
                  sections.contains(where: { $0.title == "收藏歌曲" })
            else { return }
            let key = Self.accountKey(
                qq: qqSession, netease: neteaseSession,
                kugou: kugouSession
            )
            if favoritesPollContext?.key != key {
                favoritesPollBaseline = [:]
            }
            favoritesPollContext = (
                api: api, qq: qqSession, netease: neteaseSession,
                kugou: kugouSession, key: key
            )
            favoritesPollTask?.cancel()
            favoritesPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(
                        Self.favoritesPollInterval * 1_000_000_000
                    ))
                    if Task.isCancelled { break }
                    await self?.fastPollTick()
                }
            }
        }
    }

    /// v56：停快轮询——App 退后台时由 HomeView 的 scenePhase
    /// 经 HomeViewModel 转发调用（iOS 不允许后台轮询，也不
    /// 该白耗电）。取消任务并清上下文/基线；回前台时全量
    /// 重验收尾会重新 beginFastPolling 启新一轮。
    func stopFastPolling() async {
        await MainActor.run {
            favoritesPollTask?.cancel()
            favoritesPollTask = nil
            favoritesPollContext = nil
            favoritesPollBaseline = [:]
            // v59：退后台收敛一并停（循环轮前核对也会自停，
            // 这里直接 cancel 不等下一轮；令牌递增防迟到的
            // 旧循环收尾误清新注册）。
            for (slot, task) in convergenceTasks {
                task.cancel()
                convergenceTokens[slot] =
                    (convergenceTokens[slot] ?? 0) + 1
            }
            convergenceTasks = [:]
        }
    }

    /// v56：快轮询单步——取三槽指纹与基线比对：
    /// - 前置核对：上下文账号键须仍等于服务当前账号键、App
    ///   仍在前台（scenePhase 停轮询之外的兜底自停）；全量
    ///   load / 重验在途则跳过本 tick（它们本身就是全量同步，
    ///   且其收尾会重启轮询），不叠跑。
    /// - 基线为空（新一轮第一 tick）：本 tick 指纹只记基线。
    /// - 任一槽指纹与基线不同：走分平台槽刷新（只拉变了的
    ///   槽）；v57 起不在触发前采纳新基线——发布后按刷新后
    ///   实测重建，未发布则基线不动、下 tick 重检（v56 的
    ///   预采纳 + 触发被吞 = 变化永不重检，是楔住机制之一）。
    /// - 指纹全未变：静默返回，不发布、不盖戳、不重绘
    ///   （v152；30 秒无条件全量兜底已撤销，漏检由
    ///   回前台重验/手动下拉兜底）。
    private func fastPollTick() async {
        let context = await MainActor.run {
            () -> (api: MusicSourceAPI, qq: MusicSession?,
                   netease: MusicSession?, kugou: MusicSession?, key: String)? in
            guard let context = favoritesPollContext,
                  context.key == lastAccountKey,
                  UIApplication.shared.applicationState == .active,
                  !loadInFlight, !favoritesRevalidationInFlight
            else { return nil }
            return context
        }
        guard let context else {
            // 取不到上下文：若是账号键已变或已不在前台，自停
            // 本轮（新前台触发会以新上下文重启）；若只是 load/
            // 重验在途，本 tick 跳过即可、不停轮询。
            let stale = await MainActor.run { () -> Bool in
                guard let current = favoritesPollContext
                else { return false }
                return current.key != lastAccountKey
                    || UIApplication.shared.applicationState != .active
            }
            if stale { await stopFastPolling() }
            return
        }
        let fingerprints = await context.api.favoritesFingerprints(
            qqSession: context.qq, neteaseSession: context.netease,

            kugouSession: context.kugou
        )
        if Task.isCancelled { return }
        // v152：指纹未变不发布——此前每 tick 都盖「最近
        // 校验/快轮询」戳改 lastDiagnostic（@Published），
        // 主页每 2 秒整页重绘一次。现 tick 静默比对，
        // 只有指纹变化触发的槽刷新才盖戳发布。
        // v57 立、v152 订正：决策只剩一路——指纹变化走
        // 分平台槽刷新（只拉变了的槽、立即发布），无变化
        // 静默返回（30 秒无条件全量兜底已撤销，见上）。
        // 基线采纳
        // 规则改版（楔住修复核心）：v56 是触发前先把新指纹
        // 整份采纳为基线、再触发全量重验——触发若被在途/失败
        // 吞掉，变化已被基线「确认」，此后永不重检（11:34
        // 取消三首全没跟上的机制之一）。现：变化槽的新指纹
        // 不在此采纳；槽刷新发布后由 rebuildPollBaseline 按
        // 刷新后实测重建基线，未发布（失败/让路）的槽基线
        // 保持旧值，下一 tick 必然重检。无变化槽与基线外新
        // 槽照旧静默采纳。
        enum PollAction {
            case none
            case slots([String])
        }
        let action = await MainActor.run { () -> PollAction in
            if favoritesPollBaseline.isEmpty {
                favoritesPollBaseline = fingerprints
                return .none
            }
            var changedSlots: [String] = []
            for (slot, fingerprint) in fingerprints {
                if let base = favoritesPollBaseline[slot] {
                    if base != fingerprint {
                        changedSlots.append(slot)
                    }
                } else {
                    // 基线里还没有的槽（此前取指纹失败）：静默
                    // 采纳，不单独触发——它对应的发布态刚由全
                    // 量路确立过，下一 tick 起纳入比对。
                    favoritesPollBaseline[slot] = fingerprint
                }
            }
            if !changedSlots.isEmpty {
                return .slots(changedSlots)
            }
            return .none
        }
        switch action {
        case .none:
            return
        case .slots(let changedSlots):
            // 待补跑队列里的旧账一并带上（合并、按平台序）。
            let todo = await MainActor.run { () -> [String] in
                let merged = favoritesPollPendingSlots
                    .union(changedSlots)
                favoritesPollPendingSlots = []
                return ["qq", "ne", "kg", "sq", "kgl", "mg"]
                    .filter { merged.contains($0) }
            }
            // 指纹取回期间有 load/重验抢先开跑 → 不静默丢：
            // 整队回队列并在页脚盖「快刷 ⏳排队」，load/重验
            // 收尾的 drain 立刻补跑（基线未采纳，下 tick 亦
            // 会重检，双保险）。
            let busy = await MainActor.run {
                loadInFlight || favoritesRevalidationInFlight
            }
            if busy {
                await MainActor.run {
                    favoritesPollPendingSlots.formUnion(todo)
                    var diagnostic = self.lastDiagnostic ?? ""
                    for slot in todo {
                        diagnostic = Self.stampingSlotMark(
                            into: diagnostic, slot: slot,
                            at: Date(), result: "⏳排队"
                        )
                    }
                    self.lastDiagnostic = diagnostic
                }
                return
            }
            _ = await revalidateFavoritesSlots(
                todo, api: context.api, qqSession: context.qq,
                neteaseSession: context.netease,

                kugouSession: context.kugou
            )
        }
    }

    /// v44：给诊断串盖「收藏同步 HH:mm:ss 来源」戳——旧戳整段
    /// 摘除后在末尾追加新戳，永不累积。来源只取「自动」（前台
    /// 重验、初次/登录变化后的全量加载）与「手动」（下拉刷新，
    /// 由 HomeViewModel 按 force 来源传入），用户截图即可分辨
    /// 这份列表是哪一秒、由哪条路径同步的。
    private static func stampingFavoritesSync(
        into diagnostic: String, at date: Date, source: String
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = "收藏同步 \(formatter.string(from: date)) \(source)"
        var segments = diagnostic
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("收藏同步 ") }
        segments.append(stamp)
        return segments.joined(separator: "；")
    }

    /// v47：给诊断串盖「最近校验 HH:mm:ss」戳——最近一次前台
    /// 重验取数完成的时刻，不论那一发有没有发布、键集有没有
    /// 变化。旧戳整段摘除后在末尾追加新戳，永不累积；与
    /// 「收藏同步」戳互不干扰（各自只摘自己前缀的段）。用户
    /// 看页脚即可确认心跳追验还活着、在按 30 秒节奏推进。
    private static func stampingLastCheck(
        into diagnostic: String, at date: Date
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = "最近校验 \(formatter.string(from: date))"
        var segments = diagnostic
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("最近校验 ") }
        segments.append(stamp)
        return segments.joined(separator: "；")
    }

    /// v57：盖「弃N」戳——load 结果被代际门取代/任务取消
    /// 丢弃的累计计数。旧段整段摘除后按当前计数追加，永不
    /// 累积；计数 >0 后每次整份诊断替换（load 发布）都会
    /// 补盖，楔住（反复丢弃）一眼可见。
    private static func stampingDiscard(
        into diagnostic: String, count: Int
    ) -> String {
        var segments = diagnostic
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("弃") }
        segments.append("弃\(count)")
        return segments.joined(separator: "；")
    }

    /// v57：盖「手动未达 HH:mm:ss 原因」戳——手动下拉的
    /// load 被丢弃时留下可见失败原因（手动必达的另一半：
    /// 不发布就必须留因）。旧段整段摘除后追加，永不累积。
    private static func stampingManualMiss(
        into diagnostic: String, at date: Date, reason: String
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = "手动未达 \(formatter.string(from: date)) \(reason)"
        var segments = diagnostic
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("手动未达 ") }
        segments.append(stamp)
        return segments.joined(separator: "；")
    }

    /// v57：盖单槽「快刷 平台 HH:mm:ss 结果」戳——指纹触发
    /// 的分平台刷新每槽一枚：✓N = 已发布且该平台现 N 首，
    /// ✗ = 取数失败未发布，⏳排队 = 被在途让路已入队待补跑。
    /// 按平台整段替换（前缀「快刷 QQ 」等），三平台各留最近
    /// 一次，下一张截图直接判读触发到底有没有发生、成没成。
    private static func stampingSlotMark(
        into diagnostic: String, slot: String, at date: Date,
        result: String
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let name = slotDisplayName(slot)
        let stamp = "快刷 \(name) "
            + "\(formatter.string(from: date)) \(result)"
        var segments = diagnostic
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("快刷 \(name) ") }
        segments.append(stamp)
        return segments.joined(separator: "；")
    }

    /// v59（任务一）：盖/清单槽「收敛 平台 …」戳——收敛循环

    /// 径），收敛成功时整段清除（text=nil）。按平台整段替换
    /// （前缀「收敛 QQ 」等），永不累积。
    private static func stampingConvergence(
        into diagnostic: String, slot: String, text: String?
    ) -> String {
        let name = slotDisplayName(slot)
        var segments = diagnostic
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("收敛 \(name) ") }
        if let text {
            segments.append("收敛 \(name) \(text)")
        }
        return segments.joined(separator: "；")
    }

    /// v43（ITEM W2）：把新拉到的三喜欢槽诊断段换进旧诊断串——

    /// 前缀定位旧段整段替换，旧串里没有的追加到末尾；其余槽的段
    /// 仍是上次全量加载的事实，原样保留。
    private static func mergingLikedDiagnostics(
        previous: String?, liked: [String]
    ) -> String {
        let prefixes = ["QQ 我喜欢", "网易 我喜欢",
                        "酷狗概念版 我喜欢", "酷狗 我喜欢",
                        "汽水 我喜欢", "咪咕 我喜欢"]
        var segments = (previous ?? "")
            .split(separator: "；", omittingEmptySubsequences: true)
            .map(String.init)
        for line in liked {
            guard let prefix = prefixes.first(
                where: { line.hasPrefix($0) }
            ) else { continue }
            if let index = segments.firstIndex(
                where: { $0.hasPrefix(prefix) }
            ) {
                segments[index] = line
            } else {
                segments.append(line)
            }
        }
        return segments.joined(separator: "；")
    }

    /// 本地兜底：快捷搜索入口。不是服务器推荐数据，不要冒充。
    static func localFallback(source: MusicSource) -> [RecommendationSection] {
        let keywords = ["热门", "新歌", "周杰伦", "林俊杰", "陈奕迅", "经典老歌"]
        return [RecommendationSection(
            title: "快捷搜索",
            items: keywords.map {
                RecommendationItem(
                    title: $0, subtitle: "在\(source.displayName)中搜索“\($0)”",
                    song: nil, keyword: $0
                )
            }
        )]
    }
}

// MARK: - 首页数据落盘缓存（v28，用户 11-29 11:39）

/// 首页数据（每日推荐 / 推荐歌单 / 合并收藏 + 计数与诊断）的落盘
/// 快照：Codable JSON 存 Application Support/JuheMusic/，内含账号键
/// （三平台 accountID 拼串）——加载时键对不上直接忽略，账号变了
/// 绝不串。RecommendationItem/Section 本身不是 Codable（带 UUID），
/// 经下面的 DTO 转换；Song / PlaylistRef 是 Codable 直接存。
private struct HomeFeedDiskCache: Codable {
    var savedAt: TimeInterval
    var accountKey: String
    var diagnostic: String?
    var sections: [SectionDTO]

    struct SectionDTO: Codable {
        var title: String
        var items: [ItemDTO]
        var allSongs: [Song]?
    }

    struct ItemDTO: Codable {
        var title: String
        var subtitle: String?
        var song: Song?
        var keyword: String?
        var playlist: PlaylistRef?
        var isPlaceholder: Bool
        var sourceTag: String?
    }
}

private enum HomeFeedCacheStore {
    static func load(
        matchingKey key: String
    ) -> (sections: [RecommendationSection], diagnostic: String?, savedAt: Date)? {
        guard let url = fileURL(),
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(HomeFeedDiskCache.self, from: data),
              cache.accountKey == key else { return nil }
        let sections = cache.sections.map { dto in
            RecommendationSection(
                title: dto.title,
                items: dto.items.map { item in
                    RecommendationItem(
                        title: item.title, subtitle: item.subtitle,
                        song: item.song, keyword: item.keyword,
                        playlist: item.playlist,
                        isPlaceholder: item.isPlaceholder,
                        sourceTag: item.sourceTag
                    )
                },
                allSongs: dto.allSongs
            )
        }
        return (sections, cache.diagnostic,
                Date(timeIntervalSince1970: cache.savedAt))
    }

    static func save(
        sections: [RecommendationSection], diagnostic: String, accountKey: String
    ) {
        guard let url = fileURL() else { return }
        let cache = HomeFeedDiskCache(
            savedAt: Date().timeIntervalSince1970,
            accountKey: accountKey,
            diagnostic: diagnostic,
            sections: sections.map { section in
                HomeFeedDiskCache.SectionDTO(
                    title: section.title,
                    items: section.items.map { item in
                        HomeFeedDiskCache.ItemDTO(
                            title: item.title, subtitle: item.subtitle,
                            song: item.song, keyword: item.keyword,
                            playlist: item.playlist,
                            isPlaceholder: item.isPlaceholder,
                            sourceTag: item.sourceTag
                        )
                    },
                    allSongs: section.allSongs
                )
            }
        )
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    static func clear() {
        guard let url = fileURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func fileURL() -> URL? {
        FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent("JuheMusic/home-feed-cache.json")
    }
}
