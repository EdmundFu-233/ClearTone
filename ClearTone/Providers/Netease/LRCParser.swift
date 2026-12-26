import Foundation

/// 解析 LRC / YRC 歌词，支持翻译、音译、逐字时间、重复时间戳与异常行
public enum LRCParser {

    // MARK: - 普通 LRC
    public static func parse(_ lrc: String, translation: String? = nil, romanization: String? = nil) -> [LyricLine] {
        let mainLines = parseLRC(lrc)
        let transLines = translation.map { parseLRC($0) } ?? []
        let romaLines = romanization.map { parseLRC($0) } ?? []

        // 重复时间戳后者覆盖前者
        var merged: [TimeInterval: LyricLine] = [:]
        for line in mainLines {
            merged[line.time] = line
        }
        var lines = merged.sorted { $0.key < $1.key }.map(\.value)
        attach(transLines, to: &lines, at: \.translation)
        attach(romaLines, to: &lines, at: \.romanization)
        return lines
    }

    /// 把翻译/音译按时间戳挂到主歌词上。
    ///
    /// 时间一律换算成**整数毫秒**再比较：两种格式各自做浮点运算
    /// （YRC 是 `ms / 1000`，LRC 是 `分*60 + 秒 + 小数`），同一时刻可能差一个 ulp，
    /// 直接拿 Double 当字典键会零星丢翻译。LRC 常只有百分秒精度，
    /// 所以没有精确命中时再放宽到 10ms 内最近的一行。
    private static func attach(
        _ extras: [LyricLine], to lines: inout [LyricLine],
        at keyPath: WritableKeyPath<LyricLine, String?>
    ) {
        guard !extras.isEmpty else { return }
        func milliseconds(_ time: TimeInterval) -> Int { Int((time * 1000).rounded()) }
        var byTime: [Int: String] = [:]
        for extra in extras { byTime[milliseconds(extra.time)] = extra.text }
        for index in lines.indices {
            let key = milliseconds(lines[index].time)
            for distance in 0...10 {
                if let text = byTime[key - distance] ?? byTime[key + distance] {
                    lines[index][keyPath: keyPath] = text
                    break
                }
            }
        }
    }

    // MARK: - 逐字 YRC

    private static let yrcLineRegex = try? NSRegularExpression(pattern: #"^\s*\[(\d+),(\d+)\](.*)$"#)
    /// 时间标签在**字的前面**：`(start,duration,0)字`。
    /// 字本身可以含括号，所以取「到下一个完整时间标签为止」，而不是「到下一个 ( 为止」。
    private static let yrcWordRegex = try? NSRegularExpression(
        pattern: #"\((\d+),(\d+),-?\d+\)((?:(?!\(\d+,\d+,-?\d+\)).)*)"#
    )

    /// YRC 格式（见 `api/public/docs/home.md` 的「歌词格式解析」）：
    /// `[行开始,行时长](字开始,字时长,0)字(字开始,字时长,0)字…`，单位毫秒。
    /// 文件开头可能有 `{"t":…,"c":[…]}` 形式的 JSON 元数据行，直接跳过。
    public static func parseYRC(_ yrc: String, translation: String? = nil, romanization: String? = nil) -> [LyricLine] {
        guard let lineRegex = yrcLineRegex else { return [] }

        var lines: [LyricLine] = []
        for rawLine in yrc.components(separatedBy: .newlines) {
            let nsString = rawLine as NSString
            guard let match = lineRegex.firstMatch(
                in: rawLine, range: NSRange(location: 0, length: nsString.length)
            ) else { continue }
            let startMs = Double(nsString.substring(with: match.range(at: 1))) ?? 0
            let content = nsString.substring(with: match.range(at: 3))
            let words = parseYRCWords(content)
            // 没有逐字标签的行仍显示整行文字，只是没有逐字高亮
            lines.append(LyricLine(
                time: startMs / 1000.0,
                text: words.isEmpty ? content : words.map(\.text).joined(),
                words: words.isEmpty ? nil : words
            ))
        }
        lines.sort { $0.time < $1.time }

        attach(translation.map { parseLRC($0) } ?? [], to: &lines, at: \.translation)
        attach(romanization.map { parseLRC($0) } ?? [], to: &lines, at: \.romanization)
        return lines
    }

    private static func parseYRCWords(_ content: String) -> [LyricWord] {
        guard let regex = yrcWordRegex else { return [] }
        let nsString = content as NSString
        return regex.matches(in: content, range: NSRange(location: 0, length: nsString.length)).map { match in
            let startMs = Double(nsString.substring(with: match.range(at: 1))) ?? 0
            let durationMs = Double(nsString.substring(with: match.range(at: 2))) ?? 0
            return LyricWord(
                time: startMs / 1000.0, duration: durationMs / 1000.0,
                text: nsString.substring(with: match.range(at: 3))
            )
        }
    }

    // MARK: - 基础 LRC 解析
    private static func parseLRC(_ lrc: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        let pattern = #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for rawLine in lrc.components(separatedBy: .newlines) {
            let nsString = rawLine as NSString
            let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: nsString.length))
            guard !matches.isEmpty else { continue }

            // 提取歌词文本（最后一个 ] 之后的内容）
            var textEnd = 0
            for match in matches {
                textEnd = max(textEnd, match.range.upperBound)
            }
            let text = nsString.substring(from: textEnd).trimmingCharacters(in: .whitespaces)

            for match in matches {
                guard match.numberOfRanges >= 3 else { continue }
                let minutes = Double(nsString.substring(with: match.range(at: 1))) ?? 0
                let seconds = Double(nsString.substring(with: match.range(at: 2))) ?? 0
                var fraction: Double = 0
                if match.numberOfRanges >= 4, match.range(at: 3).location != NSNotFound {
                    let fracStr = nsString.substring(with: match.range(at: 3))
                    fraction = (Double(fracStr) ?? 0) / pow(10.0, Double(fracStr.count))
                }
                let time = minutes * 60 + seconds + fraction
                lines.append(LyricLine(time: time, text: text))
            }
        }

        return lines.sorted { $0.time < $1.time }
    }

    /// 普通歌词只在换行时刷新。逐字歌词还要处理向前、向后跨过任一字的开始时间。
    static func highlightChanged(in lines: [LyricLine], from old: TimeInterval,
                                 to new: TimeInterval, offset: TimeInterval) -> Bool {
        guard old != new, !lines.isEmpty else { return false }
        let index = currentLineIndex(in: lines, at: new, offset: offset)
        guard index == currentLineIndex(in: lines, at: old, offset: offset) else { return true }
        guard let index, let words = lines[index].words else { return false }
        let low = min(old, new) + offset
        let high = max(old, new) + offset
        return words.contains { $0.time > low && $0.time <= high }
    }

    // MARK: - 二分查找当前歌词行
    public static func currentLineIndex(in lines: [LyricLine], at time: TimeInterval, offset: TimeInterval = 0) -> Int? {
        guard !lines.isEmpty else { return nil }
        let adjustedTime = time + offset
        var low = 0
        var high = lines.count - 1
        var result: Int?

        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= adjustedTime {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }
}
