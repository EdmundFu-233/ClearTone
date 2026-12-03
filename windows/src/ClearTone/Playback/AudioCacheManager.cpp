#include "Playback/AudioCacheManager.h"

#include "Core/Logging/CTLog.h"
#include "Core/Models/JsonHelpers.h"
#include "Core/Models/ModelJson.h"
#include "Core/Models/MusicError.h"
#include "Core/Persistence/StoragePaths.h"
#include "Playback/AudioCacheRetentionPolicy.h"
#include "Playback/SongQuality.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QStorageInfo>
#include <QSaveFile>
#include <QTimer>
#include <QUuid>

#include <algorithm>
#include <cmath>
#include <cstdio>

#ifdef Q_OS_WIN
#include <qt_windows.h>
#endif

namespace ct {

namespace {

const QString tempPrefix = QStringLiteral("tmp-");

QJsonObject metaToJson(const AudioCacheManager::CacheMeta& meta)
{
    QJsonObject object;
    object[QStringLiteral("formatName")] = meta.formatName;
    object[QStringLiteral("bitrateKbps")] = meta.bitrateKbps;
    object[QStringLiteral("fileExtension")] = meta.fileExtension;
    object[QStringLiteral("sizeBytes")] = static_cast<double>(meta.sizeBytes);
    object[QStringLiteral("cachedAt")] = json::dateTimeToJson(meta.cachedAt);
    if (meta.lastAccessedAt) object[QStringLiteral("lastAccessedAt")] = json::dateTimeToJson(*meta.lastAccessedAt);
    if (meta.invalidated) object[QStringLiteral("invalidated")] = true;
    if (meta.measuredBitrate) object[QStringLiteral("measuredBitrate")] = true;
    return object;
}

std::optional<AudioCacheManager::CacheMeta> metaFromJson(const QJsonValue& value)
{
    if (!value.isObject()) return std::nullopt;
    const QJsonObject object = value.toObject();
    AudioCacheManager::CacheMeta meta;
    meta.formatName = json::string(object.value(QStringLiteral("formatName")));
    meta.bitrateKbps = json::optionalInt(object.value(QStringLiteral("bitrateKbps"))).value_or(0);
    meta.fileExtension = json::string(object.value(QStringLiteral("fileExtension")));
    meta.sizeBytes = json::optionalLong(object.value(QStringLiteral("sizeBytes"))).value_or(0);
    meta.cachedAt = json::parseDateTime(object.value(QStringLiteral("cachedAt"))).value_or(QDateTime());
    if (const auto accessed = json::parseDateTime(object.value(QStringLiteral("lastAccessedAt")))) {
        meta.lastAccessedAt = *accessed;
    }
    meta.invalidated = object.value(QStringLiteral("invalidated")).toBool();
    meta.measuredBitrate = object.value(QStringLiteral("measuredBitrate")).toBool();
    return meta;
}

const QSet<QString>& cacheExtensionSet()
{
    static const QSet<QString> set = [] {
        QSet<QString> result;
        for (const QString& extension : AudioCacheManager::cacheFileExtensions()) {
            result.insert(extension.toLower());
        }
        return result;
    }();
    return set;
}

bool writeAtomicFile(const QString& path, const QByteArray& data)
{
    QSaveFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(data) == data.size() && file.commit();
}

bool replaceCacheFile(const QString& source, const QString& destination)
{
#ifdef Q_OS_WIN
    return MoveFileExW(reinterpret_cast<LPCWSTR>(source.utf16()),
        reinterpret_cast<LPCWSTR>(destination.utf16()), MOVEFILE_REPLACE_EXISTING) != 0;
#else
    return std::rename(QFile::encodeName(source).constData(), QFile::encodeName(destination).constData()) == 0;
#endif
}

QString detectContainer(const QByteArray& bytes)
{
    if (bytes.startsWith("fLaC")) return QStringLiteral("flac");
    if (bytes.mid(4, 4) == "ftyp") return QStringLiteral("m4a");
    if (bytes.startsWith("RIFF") && bytes.mid(8, 4) == "WAVE") return QStringLiteral("wav");
    if (bytes.startsWith("FORM") && (bytes.mid(8, 4) == "AIFF" || bytes.mid(8, 4) == "AIFC"))
        return QStringLiteral("aiff");
    if (bytes.startsWith("OggS") && bytes.contains("OpusHead")) return QStringLiteral("opus");
    if (bytes.startsWith("ID3")) return QStringLiteral("mp3");
    if (bytes.size() >= 2 && quint8(bytes[0]) == 0xff && (quint8(bytes[1]) & 0xe0) == 0xe0)
        return (quint8(bytes[1]) & 0xf6) == 0xf0 ? QStringLiteral("aac") : QStringLiteral("mp3");
    return {};
}

} // namespace

const QStringList& AudioCacheManager::cacheFileExtensions()
{
    static const QStringList extensions = {
        QStringLiteral("mp3"),
        QStringLiteral("m4a"),
        QStringLiteral("aac"),
        QStringLiteral("flac"),
        QStringLiteral("opus"),
        QStringLiteral("wav"),
        QStringLiteral("aiff"),
    };
    return extensions;
}

AudioCacheManager& AudioCacheManager::shared()
{
    static AudioCacheManager* instance =
        new AudioCacheManager(QDir(StoragePaths::root()).filePath(QStringLiteral("AudioCache")));
    return *instance;
}

AudioCacheManager::AudioCacheManager(QString cacheDirectory, std::function<QDateTime()> now)
    : m_cacheDirectory(std::move(cacheDirectory))
    , m_indexPath(QDir(m_cacheDirectory).filePath(QStringLiteral("index.json")))
    , m_now(std::move(now))
    , m_network(new QNetworkAccessManager())
{
    m_indexFlushTimer = new QTimer();
    m_indexFlushTimer->setSingleShot(true);
    QObject::connect(m_indexFlushTimer, &QTimer::timeout, m_indexFlushTimer, [this] { persistIndex(); });
    QDir().mkpath(m_cacheDirectory);
    refreshIndex();
}

AudioCacheManager::~AudioCacheManager()
{
    delete m_indexFlushTimer;
    delete m_network;
}

qint64 AudioCacheManager::totalCacheBytes() const
{
    qint64 total = 0;
    for (auto it = m_index.constBegin(); it != m_index.constEnd(); ++it) total += it.value().sizeBytes;
    return total;
}

QString AudioCacheManager::formattedTotalSize() const
{
    return formatBytes(totalCacheBytes());
}

bool AudioCacheManager::isCacheFile(const QString& path)
{
    const QString name = QFileInfo(path).fileName();
    if (name.startsWith(tempPrefix)) return false;
    const QString extension = QFileInfo(name).suffix().toLower();
    return cacheExtensionSet().contains(extension);
}

QStringList AudioCacheManager::cacheClearDeletionTargets(
    const QStringList& paths, const std::optional<QString>& protectedSongID)
{
    if (!protectedSongID) return paths;
    QStringList targets;
    targets.reserve(paths.size());
    for (const QString& path : paths) {
        if (QFileInfo(path).completeBaseName() != *protectedSongID) targets.append(path);
    }
    return targets;
}

QString AudioCacheManager::extensionFor(
    const std::optional<QString>& contentType, const std::optional<QUrl>& sourceURL)
{
    if (contentType && !contentType->isEmpty()) {
        const QString mediaType = contentType->split(QLatin1Char(';')).first().trimmed().toLower();
        if (mediaType == QLatin1String("audio/mpeg") || mediaType == QLatin1String("audio/mp3"))
            return QStringLiteral("mp3");
        if (mediaType == QLatin1String("audio/mp4") || mediaType == QLatin1String("audio/x-m4a")
            || mediaType == QLatin1String("audio/m4a"))
            return QStringLiteral("m4a");
        if (mediaType == QLatin1String("audio/aac") || mediaType == QLatin1String("audio/aacp"))
            return QStringLiteral("aac");
        if (mediaType == QLatin1String("audio/flac") || mediaType == QLatin1String("audio/x-flac"))
            return QStringLiteral("flac");
        if (mediaType == QLatin1String("audio/opus")) return QStringLiteral("opus");
        if (mediaType == QLatin1String("audio/wav") || mediaType == QLatin1String("audio/x-wav")
            || mediaType == QLatin1String("audio/wave"))
            return QStringLiteral("wav");
        if (mediaType == QLatin1String("audio/aiff") || mediaType == QLatin1String("audio/x-aiff"))
            return QStringLiteral("aiff");
    }
    if (sourceURL) {
        const QString extension = QFileInfo(sourceURL->path()).suffix().toLower();
        if (cacheExtensionSet().contains(extension)) return extension;
    }
    return QStringLiteral("mp3");
}

QString AudioCacheManager::formatBytes(qint64 bytes)
{
    double value = static_cast<double>(qMax<qint64>(0, bytes));
    const QStringList units = {
        QStringLiteral("B"),
        QStringLiteral("KB"),
        QStringLiteral("MB"),
        QStringLiteral("GB"),
        QStringLiteral("TB"),
    };
    int unit = 0;
    while (value >= 1024.0 && unit < units.size() - 1) {
        value /= 1024.0;
        unit += 1;
    }
    if (unit == 0) return QStringLiteral("%1 B").arg(bytes);
    QString text = QString::number(value, 'f', 2);
    while (text.endsWith(QLatin1Char('0'))) text.chop(1);
    if (text.endsWith(QLatin1Char('.'))) text.chop(1);
    return QStringLiteral("%1 %2").arg(text, units[unit]);
}

std::optional<AudioCacheManager::CachedAudio> AudioCacheManager::cachedItem(const QString& songID)
{
    auto it = m_index.constFind(songID);
    if (it == m_index.constEnd() || it->invalidated || audioCacheRetentionPolicy::isExpired(it->cachedAt, m_now(), audioCacheRetentionPolicy::maxAge()))
        return std::nullopt;
    const CacheMeta meta = *it;
    const QString path = filePathFor(songID, meta);
    if (path.isEmpty() || !QFileInfo::exists(path)) {
        m_index.remove(songID);
        m_cachedSongIDs.remove(songID);
        persistIndexSoon();
        if (stateChanged) stateChanged();
        return std::nullopt;
    }
    touchAccess(songID);
    CachedAudio audio;
    audio.url = QUrl::fromLocalFile(path);
    audio.bitrateKbps = meta.measuredBitrate ? meta.bitrateKbps : 0;
    return audio;
}

std::optional<AudioCacheManager::CacheMeta> AudioCacheManager::meta(const QString& songID) const
{
    auto it = m_index.constFind(songID);
    if (it == m_index.constEnd() || it->invalidated) return std::nullopt;
    if (audioCacheRetentionPolicy::isExpired(it->cachedAt, m_now(), audioCacheRetentionPolicy::maxAge())) return std::nullopt;
    auto result = it.value();
    result.formatName.clear();
    if (!result.measuredBitrate) result.bitrateKbps = 0;
    return result;
}

QUuid AudioCacheManager::cacheInBackground(const QString& songID, const QUrl& sourceURL, double durationSeconds)
{
    if (!m_isEnabled || songID.isEmpty() || sourceURL.isLocalFile() || m_currentCachedSongID == songID
        || m_cachingSongIDs.contains(songID) || cachedItem(songID)) return {};
    if (!hasSufficientDiskSpace()) {
        CTLog::general().warn(QStringLiteral("磁盘空间不足，跳过缓存: %1").arg(songID));
        return {};
    }
    PendingCache job;
    job.songID = songID;
    job.sourceURL = sourceURL;
    job.durationSeconds = durationSeconds;
    job.generation = m_clearGeneration;
    m_cachingSongIDs.insert(songID);
    m_pending.enqueue(job);
    if (stateChanged) stateChanged();
    pumpCacheQueue();
    return job.id;
}

void AudioCacheManager::cancelCacheJob(const QUuid& id)
{
    for (auto it = m_pending.begin(); it != m_pending.end(); ++it) {
        if (it->id != id) continue;
        m_cachingSongIDs.remove(it->songID);
        m_pending.erase(it);
        if (stateChanged) stateChanged();
        return;
    }
    if (m_runningJob && m_runningJob->id == id && m_runningReply) m_runningReply->abort();
}

bool AudioCacheManager::hasInvalidHeader(const QUrl& url)
{
    QFile file(url.toLocalFile());
    if (!file.open(QIODevice::ReadOnly)) return !file.exists();
    if (file.size() == 0) return true;
    const QByteArray header = file.read(64);
    // 只有明确损坏的片段才用于补足不提供解码错误详情的引擎。
    return header.size() >= 12 && std::all_of(header.begin(), header.end(), [](char byte) { return byte == 0; });
}

void AudioCacheManager::invalidateDamagedItem(const QString& songID, const QUrl& expectedURL)
{
    auto it = m_index.find(songID);
    if (it == m_index.end() || m_currentCachedSongID == songID) return;
    const QString path = filePathFor(songID, *it);
    if (QUrl::fromLocalFile(path) != expectedURL) return;
    if (!QFileInfo::exists(path) || QFile::remove(path)) m_index.erase(it);
    else it->invalidated = true;
    m_cachedSongIDs.remove(songID);
    persistIndex();
    if (stateChanged) stateChanged();
}

void AudioCacheManager::clearAll()
{
    ++m_clearGeneration;
    m_pending.clear();
    m_cachingSongIDs.clear();
    if (m_runningReply) m_runningReply->abort();
    const auto oldIndex = m_index;
    m_index.clear();
    QDir dir(m_cacheDirectory);
    QStringList paths;
    for (const QString& name : dir.entryList(QDir::Files | QDir::Hidden | QDir::System))
        paths.append(dir.filePath(name));
    for (const auto& path : cacheClearDeletionTargets(paths, m_currentCachedSongID)) QFile::remove(path);
    m_cachedSongIDs.clear();
    for (auto it = oldIndex.constBegin(); it != oldIndex.constEnd(); ++it) {
        if (!QFileInfo::exists(filePathFor(it.key(), *it))) continue;
        m_index.insert(it.key(), *it);
        if (!it->invalidated) m_cachedSongIDs.insert(it.key());
    }
    persistIndex();
    if (stateChanged) stateChanged();
}

QString AudioCacheManager::filePathFor(const QString& songID, const CacheMeta& meta) const
{
    if (meta.fileExtension.isEmpty()) return QString();
    return QDir(m_cacheDirectory).filePath(songID + QLatin1Char('.') + meta.fileExtension);
}

void AudioCacheManager::refreshIndex()
{
    QHash<QString, CacheMeta> loaded;
    QFile indexFile(m_indexPath);
    if (indexFile.exists()) {
        if (indexFile.open(QIODevice::ReadOnly)) {
            const QJsonDocument document = QJsonDocument::fromJson(indexFile.readAll());
            if (document.isObject()) {
                const QJsonObject object = document.object();
                for (auto it = object.constBegin(); it != object.constEnd(); ++it) {
                    if (auto meta = metaFromJson(it.value())) loaded.insert(it.key(), *meta);
                }
            } else {
                CTLog::general().warn(QStringLiteral("读取音频缓存索引失败: 数据格式异常"));
            }
        } else {
            CTLog::general().warn(QStringLiteral("读取音频缓存索引失败: 无法打开文件"));
        }
    }

    QDir dir(m_cacheDirectory);
    const QStringList listing =
        dir.exists() ? dir.entryList(QDir::Files | QDir::Hidden | QDir::System) : QStringList();
    for (const QString& name : listing) {
        if (name.startsWith(tempPrefix)) QFile::remove(dir.filePath(name));
    }

    m_index.clear();
    for (auto it = loaded.constBegin(); it != loaded.constEnd(); ++it) m_index.insert(it.key(), it.value());

    QSet<QString> present;
    for (const QString& name : listing) {
        const QString file = dir.filePath(name);
        if (!isCacheFile(file)) continue;
        const QString id = QFileInfo(name).completeBaseName();
        if (id.isEmpty()) continue;
        present.insert(id);
        auto it = m_index.find(id);
        if (it != m_index.end()) {
            const QString indexedPath = filePathFor(id, it.value());
            if (!indexedPath.isEmpty() && QFileInfo::exists(indexedPath)) continue;
        }
        m_index.remove(id);
        CacheMeta meta;
        meta.formatName = QString();
        meta.fileExtension = QFileInfo(name).suffix().toLower();
        meta.sizeBytes = QFileInfo(file).size();
        meta.cachedAt = QFileInfo(file).lastModified().toUTC();
        m_index.insert(id, meta);
    }

    const QStringList keys = m_index.keys();
    for (const QString& key : keys) {
        if (!present.contains(key)) m_index.remove(key);
    }
    m_cachedSongIDs.clear();
    for (auto it = m_index.constBegin(); it != m_index.constEnd(); ++it) {
        if (!it->invalidated) m_cachedSongIDs.insert(it.key());
    }

    persistIndex();
    purgeExpired();
}

void AudioCacheManager::persistIndex()
{
    m_indexDirty = false;
    QJsonObject root;
    for (auto it = m_index.constBegin(); it != m_index.constEnd(); ++it) {
        root.insert(it.key(), metaToJson(it.value()));
    }
    const QByteArray data = QJsonDocument(root).toJson(QJsonDocument::Compact);
    if (!writeAtomicFile(m_indexPath, data)) {
        CTLog::general().warn(QStringLiteral("写入音频缓存索引失败"));
    }
}

void AudioCacheManager::persistIndexSoon()
{
    if (m_indexDirty) return;
    m_indexDirty = true;
    m_indexFlushTimer->start(indexFlushDelayMs);
}

void AudioCacheManager::pumpCacheQueue()
{
    if (m_runningJob || m_pending.isEmpty()) return;
    const PendingCache job = m_pending.dequeue();
    m_runningJob = job;
    downloadJob(job);
}

void AudioCacheManager::downloadJob(const PendingCache& job)
{
    const QString temp = QDir(m_cacheDirectory)
                             .filePath(tempPrefix + QUuid::createUuid().toString(QUuid::WithoutBraces));
    auto file = std::make_shared<QFile>(temp);
    if (!file->open(QIODevice::WriteOnly)) {
        CTLog::general().warn(QStringLiteral("音频缓存失败 [%1]: 无法写入临时文件").arg(job.songID));
        finishCacheJob(job);
        return;
    }
    QNetworkRequest request(job.sourceURL);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    request.setTransferTimeout(downloadTimeoutMs);
    request.setAttribute(QNetworkRequest::CacheLoadControlAttribute, QNetworkRequest::AlwaysNetwork);
    request.setAttribute(QNetworkRequest::CacheSaveControlAttribute, false);
    QNetworkReply* reply = m_network->get(request);
    m_runningReply = reply;
    auto writeOK = std::make_shared<bool>(true);
    // 边下边写：QNetworkReply 默认把整个响应体缓存在内存里，一首无损的
    // 大小在几十 MB，会造成明显的内存尖峰（播放时内存暴涨的主因之一）。
    reply->setReadBufferSize(256 * 1024);
    QObject::connect(reply, &QNetworkReply::readyRead, reply, [reply, file, writeOK] {
        if (!reply->isOpen()) return;
        const auto bytes = reply->readAll();
        if (file->write(bytes) != bytes.size()) *writeOK = false;
    });
    QObject::connect(reply, &QNetworkReply::finished, reply, [this, job, temp, reply, file, writeOK] {
        reply->deleteLater();
        const auto tail = reply->isOpen() ? reply->readAll() : QByteArray{};
        if (!tail.isEmpty() && file->write(tail) != tail.size()) *writeOK = false;
        file->close();
        const int statusCode = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        // status 0 = 非 HTTP 协议（data:/qrc 等）；HTTP 请求仍必须是 2xx。
        const bool statusOk = statusCode == 0 ? true : (statusCode >= 200 && statusCode <= 299);
        if (job.generation != m_clearGeneration || reply->error() == QNetworkReply::OperationCanceledError
            || m_currentCachedSongID == job.songID) {
            QFile::remove(temp);
            finishCacheJob(job);
            return;
        }
        if (!*writeOK || reply->error() != QNetworkReply::NoError || !statusOk || file->size() <= 0) {
            QFile::remove(temp);
            if (reply->error() != QNetworkReply::NoError || !statusOk) {
                CTLog::general().warn(
                    QStringLiteral("音频缓存失败 [%1]: %2")
                        .arg(job.songID, CTLog::sanitize(reply->errorString())));
            } else {
                CTLog::general().warn(QStringLiteral("音频缓存失败 [%1]: 响应为空").arg(job.songID));
            }
            finishCacheJob(job);
            return;
        }
        const QString contentType = reply->header(QNetworkRequest::ContentTypeHeader).toString();
        const std::optional<QString> mediaType =
            contentType.isEmpty() ? std::nullopt : std::optional<QString>(contentType);
        QFile input(temp);
        QString extension;
        if (input.open(QIODevice::ReadOnly)) {
            extension = detectContainer(input.read(64));
            input.close();
        }
        if (extension.isEmpty()) extension = extensionFor(mediaType, job.sourceURL);
        const QString destination = QDir(m_cacheDirectory).filePath(job.songID + QLatin1Char('.') + extension);
        const QString oldPath = filePathFor(job.songID, m_index.value(job.songID));
        const bool installed = replaceCacheFile(temp, destination);
        const bool removedOld = installed
            && (oldPath == destination || !QFileInfo::exists(oldPath) || QFile::remove(oldPath));
        if (!installed || !removedOld) {
            if (installed) QFile::remove(destination);
            QFile::remove(temp);
            CTLog::general().warn(QStringLiteral("音频缓存失败 [%1]: 无法替换文件").arg(job.songID));
            finishCacheJob(job);
            return;
        }
        // 后缀供文件定位，当前编码在播放器选定音轨后读取。
        commitDownload(job, destination, QString(), extension, QFileInfo(destination).size());
        finishCacheJob(job);
    });
}

void AudioCacheManager::commitDownload(const PendingCache& job, const QString& path, const QString& formatName,
    const QString& extension, qint64 sizeBytes)
{
    if (job.generation != m_clearGeneration) {
        QFile::remove(path);
        CTLog::general().info(QStringLiteral("丢弃已过期的缓存结果: %1").arg(job.songID));
        return;
    }
    CacheMeta meta;
    meta.formatName = formatName;
    meta.bitrateKbps = songQualityPolicy::derivedBitrateKbps(sizeBytes, job.durationSeconds).value_or(0);
    meta.measuredBitrate = meta.bitrateKbps > 0;
    meta.fileExtension = extension;
    meta.sizeBytes = sizeBytes;
    meta.cachedAt = m_now();
    meta.lastAccessedAt = meta.cachedAt;
    m_index[job.songID] = meta;
    m_cachedSongIDs.insert(job.songID);
    persistIndex();
    purgeExpired();
    trimIfNeeded();
    CTLog::general().info(QStringLiteral("音频缓存完成: %1 (%2 bytes)").arg(job.songID).arg(meta.sizeBytes));
}

void AudioCacheManager::finishCacheJob(const PendingCache& job)
{
    if (job.generation == m_clearGeneration) m_cachingSongIDs.remove(job.songID);
    m_runningReply = nullptr;
    m_runningJob.reset();
    if (stateChanged) stateChanged();
    pumpCacheQueue();
}

void AudioCacheManager::touchAccess(const QString& songID)
{
    auto it = m_index.find(songID);
    if (it == m_index.end()) return;
    const QDateTime now = m_now();
    const QDateTime last = it->lastAccessedAt.value_or(it->cachedAt);
    if (last.msecsTo(now) < accessTouchIntervalMs) return;
    it->lastAccessedAt = now;
    persistIndexSoon();
}

int AudioCacheManager::purgeExpired()
{
    QHash<QString, QDateTime> cachedAtByID;
    for (auto it = m_index.constBegin(); it != m_index.constEnd(); ++it) {
        cachedAtByID.insert(it.key(), it.value().cachedAt);
    }
    const QSet<QString> expired = audioCacheRetentionPolicy::expiredIDs(cachedAtByID, m_now(), audioCacheRetentionPolicy::maxAge());
    if (expired.isEmpty()) return 0;

    int removed = 0;
    for (const QString& songID : expired) {
        if (m_currentCachedSongID && songID == *m_currentCachedSongID) continue;
        auto it = m_index.constFind(songID);
        const QString path = it != m_index.constEnd() ? filePathFor(songID, it.value()) : QString();
        if (QFileInfo::exists(path) && !QFile::remove(path)) continue;
        if (m_index.remove(songID)) {
            m_cachedSongIDs.remove(songID);
            removed += 1;
        }
    }
    persistIndex();
    CTLog::general().info(QStringLiteral("音频缓存过期清理: %1 条超过 %2 天")
                              .arg(expired.size())
                              .arg(audioCacheRetentionPolicy::maxAgeSeconds / (24 * 60 * 60)));
    return removed;
}

void AudioCacheManager::trimIfNeeded()
{
    if (totalCacheBytes() <= maxCacheBytes) return;

    struct Entry {
        QString id;
        QString path;
        QDateTime sortKey;
    };
    QList<Entry> entries;
    QDir dir(m_cacheDirectory);
    const QStringList names = dir.entryList(QDir::Files);
    for (const QString& name : names) {
        const QString file = dir.filePath(name);
        if (!isCacheFile(file)) continue;
        const QString id = QFileInfo(name).completeBaseName();
        auto it = m_index.constFind(id);
        if (it == m_index.constEnd()) continue;
        entries.append({id, file, it->lastAccessedAt.value_or(it->cachedAt)});
    }
    std::stable_sort(entries.begin(), entries.end(),
        [](const Entry& left, const Entry& right) { return left.sortKey < right.sortKey; });

    bool changed = false;
    for (const Entry& entry : entries) {
        if (totalCacheBytes() <= maxCacheBytes) break;
        if (m_currentCachedSongID && entry.id == *m_currentCachedSongID) continue;
        if (QFileInfo::exists(entry.path) && !QFile::remove(entry.path)) continue;
        if (m_index.remove(entry.id)) {
            m_cachedSongIDs.remove(entry.id);
            changed = true;
        }
    }
    if (changed) persistIndex();
}

bool AudioCacheManager::hasSufficientDiskSpace() const
{
    QStorageInfo storage(m_cacheDirectory);
    if (!storage.isValid() || !storage.isReady()) return true;
    return storage.bytesAvailable() > requiredFreeBytes;
}

} // namespace ct
