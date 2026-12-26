import XCTest

final class LRCParserTests: XCTestCase {

    func testHighlightChangesOnlyAtLineOrWordBoundaries() {
        let lines = [
            LyricLine(time: 1, text: "one"),
            LyricLine(time: 5, text: "two", words: [
                LyricWord(time: 5.25, duration: 0.1, text: "t"),
                LyricWord(time: 6, duration: 0.1, text: "wo")
            ])
        ]
        func changed(_ from: Double, _ to: Double, offset: Double = 0) -> Bool {
            LRCParser.highlightChanged(in: lines, from: from, to: to, offset: offset)
        }
        XCTAssertFalse(changed(0, 0.5))
        XCTAssertTrue(changed(0.5, 1))
        XCTAssertFalse(changed(1, 4.99))
        XCTAssertTrue(changed(1, 5))
        XCTAssertTrue(changed(5, 5.25))
        XCTAssertFalse(changed(5.25, 5.8))
        XCTAssertTrue(changed(6, 5.9))
        XCTAssertTrue(changed(5, 5.5, offset: 0.5))
        XCTAssertFalse(changed(6, 6.5))
        XCTAssertTrue(changed(6, 0))
    }

    func testBasicLRC() {
        let lrc = """
        [00:01.00]第一行
        [00:05.50]第二行
        [00:10.00]第三行
        """
        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].time, 1.0)
        XCTAssertEqual(lines[1].time, 5.5)
        XCTAssertEqual(lines[0].text, "第一行")
    }

    func testDuplicateTimestamps() {
        // 重复时间戳会被合并（后者覆盖前者），这是预期行为
        let lrc = """
        [00:01.00]同一时间
        [00:01.00]重复时间
        [00:02.00]下一行
        """
        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].text, "重复时间") // 后者覆盖
        XCTAssertEqual(lines[1].text, "下一行")
    }

    func testMalformedLines() {
        let lrc = """
        [invalid]无效行
        [00:01.00]正常行
        []
        [00:02.00]
        """
        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 2) // 只有两行有效
    }

    func testTranslationMerge() {
        let lrc = "[00:01.00]你好"
        let trans = "[00:01.00]Hello"
        let lines = LRCParser.parse(lrc, translation: trans)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].translation, "Hello")
    }

    func testBinarySearch() {
        let lines = [
            LyricLine(time: 1.0, text: "a"),
            LyricLine(time: 5.0, text: "b"),
            LyricLine(time: 10.0, text: "c"),
            LyricLine(time: 20.0, text: "d"),
        ]

        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 0), nil)
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 1.0), 0)
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 3.0), 0)
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 5.0), 1)
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 15.0), 2)
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 25.0), 3)
    }

    func testBinarySearchWithOffset() {
        let lines = [
            LyricLine(time: 5.0, text: "a"),
            LyricLine(time: 10.0, text: "b"),
        ]

        // 偏移 -2 秒：实际时间 7 秒对应歌词时间 5 秒
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 7.0, offset: -2.0), 0)
        // 偏移 +2 秒：实际时间 3 秒对应歌词时间 5 秒
        XCTAssertEqual(LRCParser.currentLineIndex(in: lines, at: 3.0, offset: 2.0), 0)
    }

    func testYRC() {
        let yrc = "[0,1000](0,200,0)我(200,300,0)们"
        let lines = LRCParser.parseYRC(yrc)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].words?.count, 2)
        XCTAssertEqual(lines[0].text, "我们")
    }

    /// YRC 歌也要带上音译。原先 `parseYRC` 收下了 `romanization` 参数却从不读它，
    /// 于是有逐字时间轴的歌永远看不到音译，只有普通 LRC 能看到。
    func testYRCMergesRomanization() {
        let yrc = "[0,1000](0,200,0)我(200,300,0)们"
        let trans = "[00:00.00]We"
        let roma = "[00:00.00]wo men"
        let lines = LRCParser.parseYRC(yrc, translation: trans, romanization: roma)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].translation, "We")
        XCTAssertEqual(lines[0].romanization, "wo men")
    }

    /// 样例取自 `api/public/docs/home.md`：时间标签在字的**前面**。
    /// 早先解析器和测试都按「字在前」写，测试一直绿，界面上却是 `16210,670,0)还没`。
    func testYRCUpstreamFormat() {
        let yrc = """
        {"t":0,"c":[{"tx":"作曲: "},{"tx":"柳重言"}]}
        [16210,3460](16210,670,0)还(16880,410,0)没(17290,500,0)好
        [20000,900](20000,300,0)Hello (20300,300,0)(oh) (20600,300,0)[la]
        """
        let lines = LRCParser.parseYRC(yrc)
        XCTAssertEqual(lines.map(\.text), ["还没好", "Hello (oh) [la]"])
        XCTAssertEqual(lines[0].words?.map(\.text), ["还", "没", "好"])
        XCTAssertEqual(lines[0].words?[1].time ?? 0, 16.88, accuracy: 0.0001)
        XCTAssertEqual(lines[0].words?[1].duration ?? 0, 0.41, accuracy: 0.0001)
    }

    /// 两种格式各自做浮点运算，同一毫秒不能因为差一个 ulp 就丢翻译。
    func testYRCTranslationMatchesEveryMillisecond() {
        for ms in stride(from: 0, to: 600_000, by: 37) {
            let stamp = String(format: "[%02d:%02d.%03d]", ms / 60000, ms / 1000 % 60, ms % 1000)
            let lines = LRCParser.parseYRC("[\(ms),10](\(ms),10,0)字", translation: stamp + "word")
            XCTAssertEqual(lines.first?.translation, "word", "ms=\(ms)")
        }
    }

    func testTranslationToleratesCentisecondPrecisionOnly() {
        let yrc = "[16217,10](16217,10,0)字"
        XCTAssertEqual(LRCParser.parseYRC(yrc, translation: "[00:16.21]near").first?.translation, "near")
        XCTAssertNil(LRCParser.parseYRC(yrc, translation: "[00:16.30]far").first?.translation)
    }
}
