#include <QtTest>

#include "Playback/PlayingSourceInfo.h"

using namespace ct;

namespace {

AudioQuality makeQuality(
    QualityLevel level, std::optional<int> bitrate = std::nullopt, std::optional<QString> codec = std::nullopt)
{
    AudioQuality quality;
    quality.level = level;
    quality.bitrate = std::move(bitrate);
    quality.codec = std::move(codec);
    quality.isActual = true;
    return quality;
}

std::optional<PlayingSourceInfo> describe(const std::optional<AudioQuality>& quality,
    QualityLevel requested = QualityLevel::ExHigh, bool fromCache = false,
    const std::optional<QString>& cacheFormat = std::nullopt,
    const std::optional<int>& cacheBitrate = std::nullopt, bool caching = false)
{
    return playingSourceFormatter::describe(
        quality, requested, fromCache, cacheFormat, cacheBitrate, caching);
}

} // namespace

class PlayingSourceFormatterTests : public QObject {
    Q_OBJECT

private slots:
    void testFreshSongShowsStreamBitrateNotCache();
    void testCachingDoesNotReplaceStreamBitrate();
    void testCachedButStreamingOnlineKeepsStreamBitrate();
    void testPlayingFromCacheShowsCacheFormat();
    void testFromCacheWithoutMetaKeepsCacheIdentity();
    void testLevelWithoutBitrateShowsLevelOnly();
    void testCodecWithoutBitrateShowsCodec();
    void testCodecIsNormalized();
    void testUnknownQualityWithoutBitrateIsHidden();
    void testNonPositiveBitrateIsIgnored();
    void testDetailContainsRequestedAndActualQuality();
};

void PlayingSourceFormatterTests::testFreshSongShowsStreamBitrateNotCache()
{
    const auto info = describe(makeQuality(QualityLevel::ExHigh, 320, QStringLiteral("mp3")));
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("MP3 320k"));
    QCOMPARE(info->shortText, QStringLiteral("MP3"));
    QVERIFY(!info->isFromCache);
    QCOMPARE(info->cache.kind, CacheHint::Kind::None);
}

void PlayingSourceFormatterTests::testCachingDoesNotReplaceStreamBitrate()
{
    const auto info = describe(
        makeQuality(QualityLevel::ExHigh, 320, QStringLiteral("MP3")), QualityLevel::ExHigh,
        false, std::nullopt, std::nullopt, true);
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("MP3 320k"));
    QCOMPARE(info->cache.kind, CacheHint::Kind::Caching);
    QVERIFY(info->detail.contains(QStringLiteral("正在写入")));
}

void PlayingSourceFormatterTests::testCachedButStreamingOnlineKeepsStreamBitrate()
{
    const auto info = describe(makeQuality(QualityLevel::Lossless, 1411, QStringLiteral("flac")),
        QualityLevel::ExHigh, false, QStringLiteral("OPUS"), 128);
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("FLAC 1411k"));
    QVERIFY(!info->isFromCache);
    QCOMPARE(info->cache.kind, CacheHint::Kind::Cached);
    QCOMPARE(info->cache.format, QStringLiteral("OPUS"));
    QCOMPARE(info->cache.bitrateKbps, 128);
    QVERIFY(info->detail.contains(QStringLiteral("本地缓存：可用 OPUS 128 kbps")));
}

void PlayingSourceFormatterTests::testPlayingFromCacheShowsCacheFormat()
{
    const auto info = describe(makeQuality(QualityLevel::Unknown, 128, QStringLiteral("AAC")), QualityLevel::ExHigh,
        true, QStringLiteral("OPUS"), 128);
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("AAC 128k"));
    QCOMPARE(info->shortText, QStringLiteral("AAC"));
    QVERIFY(info->isFromCache);
    QVERIFY(info->detail.contains(QStringLiteral("正在播放本地缓存")));
}

void PlayingSourceFormatterTests::testFromCacheWithoutMetaKeepsCacheIdentity()
{
    const auto info =
        describe(makeQuality(QualityLevel::ExHigh, 320), QualityLevel::ExHigh, true);
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("320k"));
    QVERIFY(info->isFromCache);
}

void PlayingSourceFormatterTests::testLevelWithoutBitrateShowsLevelOnly()
{
    const auto info = describe(makeQuality(QualityLevel::Standard));
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("标准"));
    QCOMPARE(info->shortText, QStringLiteral("标准"));
}

void PlayingSourceFormatterTests::testCodecWithoutBitrateShowsCodec()
{
    const auto info = describe(makeQuality(QualityLevel::Unknown, std::nullopt, QStringLiteral("flac")));
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("FLAC"));
}

void PlayingSourceFormatterTests::testCodecIsNormalized()
{
    const auto info = describe(makeQuality(QualityLevel::ExHigh, 320, QStringLiteral(" mp3 ")));
    QVERIFY(info.has_value());
    QCOMPARE(info->text, QStringLiteral("MP3 320k"));

    const auto blank = describe(makeQuality(QualityLevel::ExHigh, 320, QStringLiteral("  ")));
    QVERIFY(blank.has_value());
    QCOMPARE(blank->text, QStringLiteral("320k"));
}

void PlayingSourceFormatterTests::testUnknownQualityWithoutBitrateIsHidden()
{
    QVERIFY(!describe(makeQuality(QualityLevel::Unknown), QualityLevel::Unknown).has_value());
    QVERIFY(!describe(std::nullopt, QualityLevel::Unknown).has_value());
}

void PlayingSourceFormatterTests::testNonPositiveBitrateIsIgnored()
{
    QVERIFY(!describe(makeQuality(QualityLevel::Unknown, 0), QualityLevel::Unknown).has_value());
}

void PlayingSourceFormatterTests::testDetailContainsRequestedAndActualQuality()
{
    const auto info = describe(makeQuality(QualityLevel::Higher, 192, QStringLiteral("AAC")),
        QualityLevel::ExHigh);
    QVERIFY(info.has_value());
    QVERIFY(info->detail.contains(QStringLiteral("当前音轨：AAC 192k")));
    QVERIFY(info->detail.contains(QStringLiteral("请求音质：极高")));
    QVERIFY(info->detail.contains(QStringLiteral("接口音质：较高")));
    QVERIFY(info->detail.contains(QStringLiteral("本地缓存：无")));
}

QTEST_MAIN(PlayingSourceFormatterTests)
#include "tst_playing_source.moc"
