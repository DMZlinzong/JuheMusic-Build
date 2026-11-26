import Foundation

/// 一行歌词。
struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    /// 歌词时间（秒，含 [offset:] 修正后）。
    let time: TimeInterval
    let text: String
}

/// 解析后的整份歌词。
struct ParsedLyrics: Equatable {
    /// 按时间升序排列的歌词行。
    let lines: [LyricLine]
    /// [offset:] 标签的毫秒偏移（已折算进每行的 time）。
    let offsetMilliseconds: Int
    let title: String?
    let artist: String?
    let album: String?
    let creator: String?

    static let empty = ParsedLyrics(
        lines: [], offsetMilliseconds: 0,
        title: nil, artist: nil, album: nil, creator: nil
    )

    /// 二分查找：给定播放进度，返回当前应显示的那一行。
    /// 进度在第一行之前时返回 nil（此时显示为空或显示歌曲信息）。
    func line(at time: TimeInterval) -> LyricLine? {
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count - 1
        var result: LyricLine?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= time {
                result = lines[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }

    /// 当前行在数组中的下标（歌词页自动滚动用）。
    func indexOfLine(at time: TimeInterval) -> Int? {
        guard let current = line(at: time) else { return nil }
        return lines.firstIndex(of: current)
    }
}
