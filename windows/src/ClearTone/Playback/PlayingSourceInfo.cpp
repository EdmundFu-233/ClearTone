#include "Playback/PlayingSourceInfo.h"

#include <QStringList>

namespace ct::playingSourceFormatter {

std::optional<PlayingSourceInfo> describe(const std::optional<AudioQuality>& actualQuality,
    QualityLevel requestedLevel, bool isFromCache, const std::optional<QString>& cacheFormat,
    const std::optional<int>& cacheBitrateKbps, bool isCaching, bool isPreview)
{
    const QString codec = actualQuality && actualQuality->codec
        ? actualQuality->codec->trimmed().toUpper() : QString();
    const int bitrate = actualQuality ? actualQuality->bitrate.value_or(0) : 0;
    QStringList sourceParts;
    if (!codec.isEmpty()) sourceParts << codec;
    if (bitrate > 0) sourceParts << QStringLiteral("%1k").arg(bitrate);
    const QString source = sourceParts.join(QLatin1Char(' '));
    const bool hasRequest = requestedLevel != QualityLevel::Unknown;
    const bool hasResponse = actualQuality && actualQuality->level != QualityLevel::Unknown;

    const int hz = actualQuality ? actualQuality->sampleRate.value_or(0) : 0;
    const int bits = actualQuality ? actualQuality->bitDepth.value_or(0) : 0;
    const QString rate = hz > 0 && hz <= 768000
        ? QString::number(hz / 1000.0, 'g', 6) + QStringLiteral(" kHz") : QString();
    const QString depth = bits > 0 && bits <= 64 ? QStringLiteral("%1 bit").arg(bits) : QString();

    PlayingSourceInfo info;
    info.isFromCache = isFromCache;
    if (!source.isEmpty()) info.text = source;
    else if (!rate.isEmpty()) info.text = rate;
    else if (!depth.isEmpty()) info.text = depth;
    else if (isFromCache) info.text = QStringLiteral("本地缓存");
    else if (hasResponse) info.text = quality::displayName(actualQuality->level);
    else if (hasRequest) info.text = QStringLiteral("请求 %1").arg(quality::displayName(requestedLevel));
    else return std::nullopt;
    info.shortText = codec.isEmpty() ? info.text : codec;

    QStringList specs;
    if (!codec.isEmpty()) specs << codec;
    if (bitrate > 0) specs << QStringLiteral("%1 kbps").arg(bitrate);
    if (!rate.isEmpty()) specs << rate;
    if (!depth.isEmpty()) specs << depth;
    const QString origin = isFromCache ? QStringLiteral("本地缓存")
        : isPreview ? QStringLiteral("试听") : hasRequest ? QStringLiteral("在线") : QStringLiteral("本地文件");
    if (specs.isEmpty() && hasResponse) specs << quality::displayName(actualQuality->level);
    if (specs.isEmpty() && hasRequest && !isFromCache) specs << info.text;
    if (actualQuality || isFromCache) specs.prepend(origin);
    info.summary = specs.join(QStringLiteral(" · "));

    QStringList detail;
    if (actualQuality || isFromCache) detail << QStringLiteral("音源：%1").arg(origin);
    if (!rate.isEmpty()) detail << QStringLiteral("采样率：%1").arg(rate);
    if (!depth.isEmpty()) detail << QStringLiteral("位深：%1").arg(depth);
    if (hasRequest && !isFromCache) detail << QStringLiteral("请求音质：%1").arg(quality::displayName(requestedLevel));
    if (hasResponse && !isFromCache) detail << QStringLiteral("接口音质：%1").arg(quality::displayName(actualQuality->level));
    if (!source.isEmpty()) {
        detail << (isFromCache ? QStringLiteral("正在播放本地缓存：%1").arg(source)
                               : QStringLiteral("当前音轨：%1").arg(source));
    }
    if (isCaching) {
        info.cache = CacheHint::caching();
        detail << QStringLiteral("本地缓存：正在写入");
    } else if (cacheFormat) {
        info.cache = CacheHint::cached(*cacheFormat, cacheBitrateKbps.value_or(0));
        if (!isFromCache) {
            QString line = QStringLiteral("本地缓存：可用");
            if (!cacheFormat->isEmpty()) line += QLatin1Char(' ') + *cacheFormat;
            if (cacheBitrateKbps && *cacheBitrateKbps > 0) line += QStringLiteral(" %1 kbps").arg(*cacheBitrateKbps);
            detail << line;
        }
    } else if (hasRequest && !isFromCache) {
        detail << QStringLiteral("本地缓存：无");
    }
    info.detail = detail.join(QLatin1Char('\n'));
    return info;
}

} // namespace ct::playingSourceFormatter
