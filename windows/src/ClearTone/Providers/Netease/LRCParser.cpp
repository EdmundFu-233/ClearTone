#include "Providers/Netease/LRCParser.h"

#include <QHash>
#include <QRegularExpression>

#include <algorithm>
#include <cmath>
#include <map>

namespace ct {

namespace {

const QRegularExpression& timePattern()
{
    static const QRegularExpression pattern(
        QStringLiteral(R"(\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\])"));
    return pattern;
}

const QRegularExpression& yrcLinePattern()
{
    static const QRegularExpression pattern(QStringLiteral(R"(^\s*\[(\d+),(\d+)\](.*)$)"));
    return pattern;
}

const QRegularExpression& yrcWordPattern()
{
    // 时间标签在字的前面：`(start,duration,0)字`。字本身可以含括号，
    // 所以取「到下一个完整时间标签为止」，而不是「到下一个 ( 为止」。
    static const QRegularExpression pattern(
        QStringLiteral(R"(\((\d+),(\d+),-?\d+\)((?:(?!\(\d+,\d+,-?\d+\)).)*))"));
    return pattern;
}

double parseDouble(const QString& text)
{
    bool ok = false;
    const double value = text.toDouble(&ok);
    return ok ? value : 0.0;
}

bool byTime(const LyricLine& left, const LyricLine& right)
{
    return left.time < right.time;
}

QList<LyricLine> parseLrcText(const QString& lrc)
{
    QList<LyricLine> lines;
    const QStringList rawLines = lrc.split(QLatin1Char('\n'));
    for (QString line : rawLines) {
        while (line.endsWith(QLatin1Char('\r'))) line.chop(1);

        QList<QRegularExpressionMatch> matches;
        qsizetype textEnd = 0;
        QRegularExpressionMatchIterator iterator = timePattern().globalMatch(line);
        while (iterator.hasNext()) {
            const QRegularExpressionMatch match = iterator.next();
            matches.append(match);
            textEnd = qMax(textEnd, match.capturedEnd(0));
        }
        if (matches.isEmpty()) continue;

        const QString text = line.mid(textEnd).trimmed();
        for (const QRegularExpressionMatch& match : matches) {
            const double minutes = parseDouble(match.captured(1));
            const double seconds = parseDouble(match.captured(2));
            double fraction = 0.0;
            const QString fractionText = match.captured(3);
            if (!fractionText.isEmpty()) {
                fraction = parseDouble(fractionText)
                    / std::pow(10.0, static_cast<double>(fractionText.length()));
            }
            LyricLine lyric;
            lyric.time = minutes * 60 + seconds + fraction;
            lyric.text = text;
            lines.append(lyric);
        }
    }
    std::stable_sort(lines.begin(), lines.end(), byTime);
    return lines;
}

QList<LyricWord> parseYRCWords(const QString& content)
{
    QList<LyricWord> words;
    QRegularExpressionMatchIterator iterator = yrcWordPattern().globalMatch(content);
    while (iterator.hasNext()) {
        const QRegularExpressionMatch match = iterator.next();
        LyricWord word;
        word.time = parseDouble(match.captured(1)) / 1000.0;
        word.duration = parseDouble(match.captured(2)) / 1000.0;
        word.text = match.captured(3);
        words.append(word);
    }
    return words;
}

/// 把翻译/音译按时间戳挂到主歌词上。时间换算成整数毫秒再比较：
/// 两种格式各自做浮点运算，同一时刻可能差一个 ulp，直接拿 double 当键会零星丢翻译。
/// LRC 常只有百分秒精度，没有精确命中时放宽到 10ms 内最近的一行。
void attachByTime(const std::optional<QString>& extra, QList<LyricLine>& lines,
    std::optional<QString> LyricLine::*field)
{
    if (!extra || extra->isEmpty()) return;
    const auto milliseconds = [](double time) { return static_cast<qint64>(std::llround(time * 1000)); };
    QHash<qint64, QString> byMillisecond;
    for (const LyricLine& line : parseLrcText(*extra)) byMillisecond.insert(milliseconds(line.time), line.text);
    if (byMillisecond.isEmpty()) return;
    for (LyricLine& line : lines) {
        const qint64 key = milliseconds(line.time);
        for (qint64 distance = 0; distance <= 10; ++distance) {
            auto found = byMillisecond.constFind(key - distance);
            if (found == byMillisecond.constEnd()) found = byMillisecond.constFind(key + distance);
            if (found == byMillisecond.constEnd()) continue;
            line.*field = *found;
            break;
        }
    }
}

} // namespace

QList<LyricLine> LRCParser::parse(const QString& lrc,
    const std::optional<QString>& translation, const std::optional<QString>& romanization)
{
    std::map<double, LyricLine> merged;
    for (const LyricLine& line : parseLrcText(lrc)) merged[line.time] = line;

    QList<LyricLine> result;
    result.reserve(static_cast<qsizetype>(merged.size()));
    for (auto& entry : merged) result.append(entry.second);
    attachByTime(translation, result, &LyricLine::translation);
    attachByTime(romanization, result, &LyricLine::romanization);
    return result;
}

/// YRC 格式：`[行开始,行时长](字开始,字时长,0)字(字开始,字时长,0)字…`，单位毫秒。
/// 开头可能有 `{"t":…,"c":[…]}` 形式的 JSON 元数据行，直接跳过。
QList<LyricLine> LRCParser::parseYRC(const QString& yrc,
    const std::optional<QString>& translation, const std::optional<QString>& romanization)
{
    QList<LyricLine> lines;
    for (QString rawLine : yrc.split(QLatin1Char('\n'))) {
        while (rawLine.endsWith(QLatin1Char('\r'))) rawLine.chop(1);
        const QRegularExpressionMatch match = yrcLinePattern().match(rawLine);
        if (!match.hasMatch()) continue;
        const QString content = match.captured(3);
        const QList<LyricWord> words = parseYRCWords(content);

        LyricLine line;
        line.time = parseDouble(match.captured(1)) / 1000.0;
        // 没有逐字标签的行仍显示整行文字，只是没有逐字高亮
        if (words.isEmpty()) {
            line.text = content;
        } else {
            for (const LyricWord& word : words) line.text += word.text;
            line.words = words;
        }
        lines.append(line);
    }
    std::stable_sort(lines.begin(), lines.end(), byTime);
    attachByTime(translation, lines, &LyricLine::translation);
    attachByTime(romanization, lines, &LyricLine::romanization);
    return lines;
}

std::optional<int> LRCParser::currentLineIndex(
    const QList<LyricLine>& lines, double time, double offset)
{
    if (lines.isEmpty()) return std::nullopt;
    const double adjusted = time + offset;
    int low = 0;
    int high = static_cast<int>(lines.size()) - 1;
    std::optional<int> result;

    while (low <= high) {
        const int mid = (low + high) / 2;
        if (lines.at(mid).time <= adjusted) {
            result = mid;
            low = mid + 1;
        } else {
            high = mid - 1;
        }
    }
    return result;
}

} // namespace ct
