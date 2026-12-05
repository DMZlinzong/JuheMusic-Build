import Foundation

/// 播放队列持久化：把队列快照写成 JSON 文件，打开 App 时读回恢复。
/// 对标安卓 Room QueueSnapshotEntity（id = 1 的单行快照）：
/// 安卓侧每次队列变化调 requestQueueCheckpoint() 写库；
/// iOS 侧每次队列/进度变化后防抖 0.5 秒写文件，启动时读回。
/// 选文件存储而不用 SwiftData 的理由：
/// 1. 快照是单行、整体读写的数据，文件 JSON 最直接，无需建模迁移；
/// 2. 与安卓侧“一份快照 JSON”的语义一一对应，便于对照；
/// 3. 无数据库文件损坏导致整个队列丢的风险之外的额外复杂度。
final class QueueStore: ObservableObject {
    static let shared = QueueStore()

    /// 快照文件：Application Support/JuheMusic/queue-snapshot.json
    let snapshotURL: URL

    private let workQueue = DispatchQueue(label: "com.example.juhemusic.ios.queue-store")
    private var pendingSnapshot: QueueSnapshot?
    private var saveWorkItem: DispatchWorkItem?

    init(directory: FileManager = .default) {
        let base = directory.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let folder = base.appendingPathComponent("JuheMusic", isDirectory: true)
        try? directory.createDirectory(at: folder, withIntermediateDirectories: true)
        self.snapshotURL = folder.appendingPathComponent("queue-snapshot.json")
    }

    /// 读回上次保存的快照。没有快照（新安装 / 从未播过歌）返回 nil，
    /// 调用方此时不应播放——安卓侧同样是“队列为空则放弃续播”。
    func load() -> QueueSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        let decoder = JSONDecoder()
        if let snapshot = try? decoder.decode(QueueSnapshot.self, from: data) { return snapshot }
        guard var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = json["items"] as? [[String: Any]],
              let current = json["currentIndex"] as? Int else { return nil }
        let kept = items.indices.filter { !LegacyMusicMigration.isRetiredSong(items[$0]) }
        guard !kept.isEmpty, kept.count < items.count else { return nil }
        let selected = kept.firstIndex(where: { $0 >= current }) ?? (kept.count - 1)
        json["items"] = kept.map { items[$0] }
        json["currentIndex"] = selected
        if kept[selected] != current { json["positionSeconds"] = 0 }
        guard let migrated = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? decoder.decode(QueueSnapshot.self, from: migrated)
    }

    /// 记录一次播放状态（队列 + 当前下标 + 进度），防抖写入。
    /// 播放中进度变化频繁，只记最新的一份；App 退到后台 / 退出时会再强制写一次。
    func record(items: [Song], currentIndex: Int, positionSeconds: TimeInterval) {
        let snapshot = QueueSnapshot(
            items: items,
            currentIndex: currentIndex,
            positionSeconds: max(0, positionSeconds),
            savedAt: Date()
        )
        workQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSnapshot = snapshot
            self.saveWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.pendingSnapshot else { return }
                self.write(pending)
                self.pendingSnapshot = nil
            }
            self.saveWorkItem = workItem
            self.workQueue.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
    }

    /// 立即写入（App 进后台、退出、切歌等关键时刻调用，不经过防抖）。
    func flush(items: [Song], currentIndex: Int, positionSeconds: TimeInterval) {
        let snapshot = QueueSnapshot(
            items: items,
            currentIndex: currentIndex,
            positionSeconds: max(0, positionSeconds),
            savedAt: Date()
        )
        workQueue.sync { [weak self] in
            guard let self else { return }
            self.saveWorkItem?.cancel()
            self.pendingSnapshot = nil
            self.write(snapshot)
        }
    }

    /// 清空快照（用户清空播放队列时调用）。
    func clear() {
        workQueue.sync { [weak self] in
            guard let self else { return }
            self.saveWorkItem?.cancel()
            self.pendingSnapshot = nil
            try? FileManager.default.removeItem(at: self.snapshotURL)
        }
    }

    private func write(_ snapshot: QueueSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: snapshotURL, options: .atomic)
    }
}
