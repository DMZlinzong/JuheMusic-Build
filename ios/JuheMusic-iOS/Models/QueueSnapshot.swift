import Foundation

/// 播放队列快照。对标安卓 Room 表 QueueSnapshotEntity（id = 1 的单行快照）：
/// 安卓侧用 `INSERT OR REPLACE INTO QueueSnapshotEntity (id, payload)` 写 id=1 的行，
/// 启动时 `SELECT * FROM QueueSnapshotEntity WHERE id = 1` 读回并恢复。
/// iOS 侧没有 Room，用一份 JSON 文件（Application Support/queue-snapshot.json）
/// 存同样的内容：队列 + 当前下标 + 播放进度 + 保存时间。
struct QueueSnapshot: Codable, Equatable {
    var items: [Song]
    var currentIndex: Int
    /// 上次播放进度（秒）。打开 App 续播时从该位置开始。
    var positionSeconds: TimeInterval
    var savedAt: Date

    var currentSong: Song? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var isEmpty: Bool { items.isEmpty }
}
