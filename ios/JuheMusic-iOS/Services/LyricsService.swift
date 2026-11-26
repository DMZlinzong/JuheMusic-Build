import Foundation

/// 歌词服务：LRC 解析 + 歌词获取。
/// LRC 解析是完整实现（不依赖任何第三方库）：
/// - 元信息标签 [ti:] [ar:] [al:] [by:] [offset:]
/// - 时间标签 [mm:ss.xx]，支持一位/两位小数，支持一行多个时间标签
/// - [offset:] 毫秒偏移：约定为“歌词应提前 offset 毫秒显示”，
///   即行时间 = 标签时间 - offset/1000（与 LX 音乐的常见处理一致）
/// - 无时间标签的行（除元信息外）忽略；空文本行保留（间奏留白需要它定位）
enum LyricsService {

    /// 解析 LRC 文本。解析失败（空文本、无有效行）返回空歌词，不抛错。
    static func parse(_ text: String) -> ParsedLyrics {
        var offsetMilliseconds = 0
        var title: String?
        var artist: String?
        var album: String?
        var creator: String?
        var lines: [LyricLine] = []

        // 时间标签：[分:秒.小数]，分可为 1 位以上，秒固定 2 位
        let timePattern = #"\[(\d+):(\d{2})(?:\.(\d{1,3}))?\]"#
        guard let timeRegex = try? NSRegularExpression(pattern: timePattern) else {
            return .empty
        }
        // 元信息标签：[ti:xxx] / [ar:xxx] / [al:xxx] / [by:xxx] / [offset:123]
        let metaPattern = #"^\[(ti|ar|al|by|offset):(.*)\]$"#
        let metaRegex = try? NSRegularExpression(pattern: metaPattern)

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if let metaRegex {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                if let match = metaRegex.firstMatch(in: line, range: range),
                   let keyRange = Range(match.range(at: 1), in: line),
                   let valueRange = Range(match.range(at: 2), in: line) {
                    let key = String(line[keyRange])
                    let value = String(line[valueRange]).trimmingCharacters(in: .whitespaces)
                    switch key {
                    case "ti": title = value
                    case "ar": artist = value
                    case "al": album = value
                    case "by": creator = value
                    case "offset": offsetMilliseconds = Int(value) ?? 0
                    default: break
                    }
                    continue
                }
            }

            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            let matches = timeRegex.matches(in: line, range: range)
            guard !matches.isEmpty else { continue }

            // 行文本 = 最后一个时间标签之后的内容。
            // 注意：NSRange 是 UTF-16 计数，歌词常含中文，必须用 utf16Offset
            // 转下标，直接用 offsetBy 会在中文行上越界或切错。
            let lastMatch = matches[matches.count - 1]
            let textStart = String.Index(
                utf16Offset: lastMatch.range.location + lastMatch.range.length,
                in: line
            )
            let lyricText = String(line[textStart...]).trimmingCharacters(in: .whitespaces)

            for match in matches {
                guard let minRange = Range(match.range(at: 1), in: line),
                      let secRange = Range(match.range(at: 2), in: line),
                      let minutes = Double(line[minRange]),
                      let seconds = Double(line[secRange]) else { continue }
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound,
                   let fracRange = Range(match.range(at: 3), in: line) {
                    let fracText = String(line[fracRange])
                    // 1 位小数是 0.1 秒，2 位是 0.01 秒，3 位是毫秒
                    let divisor = pow(10.0, Double(fracText.count))
                    fraction = (Double(fracText) ?? 0) / divisor
                }
                let tagTime = minutes * 60 + seconds + fraction
                let effectiveTime = max(0, tagTime - Double(offsetMilliseconds) / 1000.0)
                lines.append(LyricLine(time: effectiveTime, text: lyricText))
            }
        }

        lines.sort { $0.time < $1.time }
        return ParsedLyrics(
            lines: lines,
            offsetMilliseconds: offsetMilliseconds,
            title: title, artist: artist, album: album, creator: creator
        )
    }

    /// 把解析后的歌词序列化回 LRC 文本（下载歌词文件时用）。
    /// 格式：[mm:ss.xx] 文本；元信息（标题/歌手）有则写回。
    static func serialize(_ parsed: ParsedLyrics) -> String {
        var out: [String] = []
        if let title = parsed.title { out.append("[ti:\(title)]") }
        if let artist = parsed.artist { out.append("[ar:\(artist)]") }
        if let album = parsed.album { out.append("[al:\(album)]") }
        for line in parsed.lines {
            let totalHundredths = Int((line.time * 100).rounded())
            let minutes = totalHundredths / 6000
            let seconds = (totalHundredths % 6000) / 100
            let hundredths = totalHundredths % 100
            out.append(String(format: "[%02d:%02d.%02d]%@", minutes, seconds, hundredths, line.text))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// 从音源取歌词（走 MusicSourceAPI），取不到返回空歌词。
    /// 安卓侧下载时封面/歌词与音频一起保存；播放时歌词同样走这条获取。
    static func fetchLyrics(
        for song: Song,
        using api: MusicSourceAPI
    ) async -> ParsedLyrics {
        do {
            let raw = try await api.fetchLyrics(song: song)
            let parsed = parse(raw)
            return parsed.lines.isEmpty ? .empty : parsed
        } catch {
            return .empty
        }
    }

    /// 读本地同名 .lrc（已下载的歌词文件），供离线播放时显示。
    /// 与 DownloadService 的保存命名一致：Documents/JuheMusic/<歌手 - 歌名>.lrc
    static func loadLocalLyrics(for song: Song) -> ParsedLyrics? {
        let url = DownloadService.downloadsDirectory
            .appendingPathComponent(song.safeFileBaseName)
            .appendingPathExtension("lrc")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let parsed = parse(text)
        return parsed.lines.isEmpty ? nil : parsed
    }
}
