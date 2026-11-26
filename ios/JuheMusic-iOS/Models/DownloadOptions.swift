import Foundation

/// 下载内容选择：下载时让用户勾选要下的元素（音频 / 封面 / 歌词，分开选）。
/// 与安卓手机版 v6 的思路一致：默认只勾音频。
struct DownloadSelection: Codable, Equatable {
    var audio: Bool = true
    var cover: Bool = false
    var lyrics: Bool = false

    /// 默认选择：只下音频。
    static let audioOnly = DownloadSelection(audio: true, cover: false, lyrics: false)

    /// 三个全勾。
    static let all = DownloadSelection(audio: true, cover: true, lyrics: true)

    var isEmpty: Bool { !audio && !cover && !lyrics }

    /// 选中的元素个数（下载进度文案用）。
    var selectedCount: Int {
        [audio, cover, lyrics].filter { $0 }.count
    }
}

/// 单个下载元素。
enum DownloadElement: String, CaseIterable, Identifiable {
    case audio
    case cover
    case lyrics

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .audio: return "音频"
        case .cover: return "封面"
        case .lyrics: return "歌词"
        }
    }
}

/// 一次下载任务的状态。
enum DownloadState: Equatable {
    case idle
    case resolving
    case downloading(progress: Double)
    case done
    case failed(message: String)
}

/// 已下载到本地的一个文件。
struct DownloadedFile: Identifiable, Equatable {
    let id = UUID()
    var element: DownloadElement
    var fileName: String
    var url: URL
    var sizeBytes: Int64
}
