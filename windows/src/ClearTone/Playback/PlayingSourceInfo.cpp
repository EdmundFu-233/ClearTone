#include "Playback/PlayingSourceInfo.h"

#include <QStringList>

namespace ct::playingSourceFormatter {

std::optional<PlayingSourceInfo> describe(const std::optional<AudioQuality>& actualQuality,
    QualityLevel requestedLevel, bool isFromCache, const std::optional<QString>& cacheFormat,
    const std::optional<int>& cacheBitrateKbps, bool isCaching)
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

    PlayingSourceInfo info;
    info.isFromCache = isFromCache;
    if (!source.isEmpty()) info.text = source;
    else if (isFromCache) info.text = QStringLiteral("本地缓存");
    else if (hasResponse) info.text = quality::displayName(actualQuality->level);
    else if (hasRequest) info.text = QStringLiteral("请求 %1").arg(quality::displayName(requestedLevel));
    else return std::nullopt;
    info.shortText = codec.isEmpty() ? info.text : codec;

    QStringList detail;
    if (hasRequest) detail << QStringLiteral("请求音质：%1").arg(quality::displayName(requestedLevel));
    if (hasResponse) detail << QStringLiteral("接口音质：%1").arg(quality::displayName(actualQuality->level));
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
