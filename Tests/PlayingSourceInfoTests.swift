import XCTest
import Foundation

/// 音源描述的文案规则。
///
/// 核心约束（来自实际使用反馈）：**第一次听的歌必须显示在线流的码率**。
/// 后台缓存是「一开始播就写」，所以如果让缓存状态顶掉码率，
/// 一首新歌从点播放到听完，界面上显示的一直是「缓存中 / OPUS 128k」，
/// 而它此刻播的是 320k 在线流 —— 显示的码率和耳朵听到的对不上。
final class PlayingSourceFormatterTests: XCTestCase {

    private func describe(
        quality: AudioQuality?,
        requested: AudioQuality.QualityLevel? = .exhigh,
        fromCache: Bool = false,
        cacheFormat: String? = nil,
        cacheBitrate: Int? = nil,
        caching: Bool = false
    ) -> PlayingSourceInfo? {
        PlayingSourceFormatter.describe(
            actualQuality: quality,
            requestedLevel: requested,
            isFromCache: fromCache,
            cacheFormat: cacheFormat,
            cacheBitrateKbps: cacheBitrate,
            isCaching: caching
        )
    }

    func testSummaryUsesTrackSpecsAndSeparatesCache() throws {
        let quality = AudioQuality(level: .lossless, bitrate: 944, sampleRate: 44100,
                                   bitDepth: 24, isActual: true, codec: "flac")
        let info = try XCTUnwrap(describe(quality: quality, cacheFormat: "AAC", cacheBitrate: 128))
        XCTAssertEqual(info.summary, "在线 · FLAC · 944 kbps · 44.1 kHz · 24 bit")
        XCTAssertTrue(info.additionalDetails.contains("AAC 128 kbps"))
        let cached = try XCTUnwrap(describe(quality: quality, fromCache: true))
        XCTAssertTrue(cached.summary.hasPrefix("本地缓存"))
        XCTAssertFalse(cached.detail.contains("请求音质"))
        let preview = PlayingSourceFormatter.describe(actualQuality: quality, requestedLevel: .exhigh,
                                                     isFromCache: false, isPreview: true)
        XCTAssertTrue(preview?.summary.hasPrefix("试听") == true)
    }

    func testLocalTrackSkipsInvalidSpecs() throws {
        let quality = AudioQuality(level: .unknown, sampleRate: -1, bitDepth: 0, isActual: true, codec: "ALAC")
        let info = try XCTUnwrap(describe(quality: quality, requested: nil))
        XCTAssertEqual(info.summary, "本地文件 · ALAC")
        XCTAssertTrue(info.additionalDetails.isEmpty)
    }

    // MARK: 第一次听（无缓存 / 正在缓存）

    func testFreshSongShowsStreamBitrateNotCache() throws {
        let info = try XCTUnwrap(describe(quality: AudioQuality(level: .exhigh, bitrate: 320, isActual: true, codec: "mp3")))
        XCTAssertEqual(info.text, "MP3 320k", "主文案必须是「编码 + 码率」，不是网易云的档位名")
        XCTAssertEqual(info.shortText, "MP3")
        XCTAssertFalse(info.isFromCache)
        XCTAssertEqual(info.cache, .none)
    }

    /// 正在写缓存时也不能改主文案 —— 此刻耳朵听到的还是在线流
    func testCachingDoesNotReplaceStreamBitrate() throws {
        let info = try XCTUnwrap(describe(
            quality: AudioQuality(level: .lossless, bitrate: 1050, isActual: true, codec: "FLAC"),
            caching: true
        ))
        XCTAssertEqual(info.text, "FLAC 1050k")
        XCTAssertEqual(info.cache, .caching)
        XCTAssertTrue(info.detail.contains("正在写入"))
    }

    /// 已经有缓存、但这次播的是在线流：主信息仍是码率，缓存只作旁注
    func testCachedButStreamingOnlineKeepsStreamBitrate() throws {
        let info = try XCTUnwrap(describe(
            quality: AudioQuality(level: .lossless, bitrate: 1411, isActual: true, codec: "flac"),
            cacheFormat: "OPUS", cacheBitrate: 128
        ))
        XCTAssertEqual(info.text, "FLAC 1411k")
        XCTAssertFalse(info.isFromCache)
        XCTAssertEqual(info.cache, .cached(format: "OPUS", bitrateKbps: 128))
        XCTAssertTrue(info.detail.contains("本地缓存：OPUS 128 kbps"))
    }

    // MARK: 真的在播缓存文件

    func testPlayingFromCacheShowsCacheFormat() throws {
        let info = try XCTUnwrap(describe(
            quality: AudioQuality(level: .unknown, bitrate: 128, isActual: true, codec: "AAC"),
            fromCache: true,
            cacheFormat: "OPUS", cacheBitrate: 128
        ))
        XCTAssertEqual(info.text, "AAC 128k")
        XCTAssertEqual(info.shortText, "AAC")
        XCTAssertTrue(info.isFromCache)
        XCTAssertTrue(info.detail.contains("正在播放本地缓存：AAC 128k"))
    }

    /// 缓存元信息缺失时不该退回「未知」这种没意义的文案
    func testFromCacheWithoutMetaRemainsCachePlayback() {
        let info = describe(
            quality: AudioQuality(level: .exhigh, bitrate: 320, isActual: true),
            fromCache: true
        )
        XCTAssertEqual(info?.text, "320k")
        XCTAssertEqual(info?.isFromCache, true)
    }

    // MARK: 拿不到码率

    func testLevelWithoutBitrateShowsLevelOnly() throws {
        let info = try XCTUnwrap(describe(quality: AudioQuality(level: .standard, isActual: true)))
        XCTAssertEqual(info.text, "标准")
        XCTAssertEqual(info.shortText, "标准")
    }

    /// 有编码没码率：只显示编码（总比只写个档位名有用）
    func testCodecWithoutBitrateShowsCodec() throws {
        let info = try XCTUnwrap(describe(quality: AudioQuality(level: .unknown, isActual: true, codec: "flac")))
        XCTAssertEqual(info.text, "FLAC")
    }

    /// 编码大小写/空白要归一，不能把 " mp3 " 直接印到界面上
    func testCodecIsNormalized() throws {
        let info = try XCTUnwrap(describe(quality: AudioQuality(level: .exhigh, bitrate: 320, isActual: true, codec: " mp3 ")))
        XCTAssertEqual(info.text, "MP3 320k")
        let blank = try XCTUnwrap(describe(quality: AudioQuality(level: .exhigh, bitrate: 320, isActual: true, codec: "  ")))
        XCTAssertEqual(blank.text, "320k")
    }

    /// 本地文件：level 是 .unknown 又没有码率，没有任何可展示信息 → nil
    func testUnknownQualityWithoutBitrateIsHidden() {
        XCTAssertNil(describe(quality: AudioQuality(level: .unknown, isActual: true), requested: nil))
        XCTAssertNil(describe(quality: nil, requested: nil))
    }

    func testNonPositiveBitrateIsIgnored() {
        XCTAssertNil(describe(quality: AudioQuality(level: .unknown, bitrate: 0, isActual: true), requested: nil))
    }

    // MARK: tooltip 内容

    func testDetailContainsRequestedAndActualQuality() throws {
        let info = try XCTUnwrap(describe(
            quality: AudioQuality(level: .higher, bitrate: 192, isActual: true, codec: "AAC"),
            requested: .exhigh
        ))
        XCTAssertTrue(info.detail.contains("当前音轨：AAC 192k"))
        XCTAssertTrue(info.detail.contains("请求音质：极高"))
        XCTAssertTrue(info.detail.contains("接口音质：较高"))
        XCTAssertTrue(info.detail.contains("本地缓存：无"))
    }
}
