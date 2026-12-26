#include "Playback/PlayerController.h"

#include "Core/Logging/CTLog.h"
#include "Core/Models/JsonHelpers.h"
#include "Core/Models/ModelJson.h"
#include "Core/Persistence/AppSettings.h"
#include "Core/Persistence/PersistenceStore.h"
#include "Playback/AudioCacheManager.h"
#include "Providers/Netease/NeteaseProvider.h"

#include <QFileInfo>
#include <QJsonArray>
#include <QJsonObject>
#include <QNetworkInformation>

#include <algorithm>
#include <cmath>
#include <limits>
#include <utility>

namespace ct {

namespace {

PlaybackState makeState(PlaybackState::Kind kind, const QString& songId = {}, const QString& reason = {})
{
    PlaybackState state;
    state.kind = kind;
    state.songId = songId;
    state.reason = reason;
    return state;
}

QUrl toUrl(const QString& raw)
{
    if (raw.isEmpty()) return QUrl();
    const QUrl parsed(raw);
    if (parsed.isValid() && !parsed.scheme().isEmpty()) return parsed;
    return QUrl::fromLocalFile(raw);
}

} // namespace

PlayerController& PlayerController::shared()
{
    static PlayerController instance;
    return instance;
}

const QList<float>& PlayerController::availableRates()
{
    static const QList<float> rates = {0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 1.75f, 2.0f};
    return rates;
}

QString PlayerController::rateLabel(float rate)
{
    if (std::abs(rate - 1.0f) > 0.01f) {
        const double rounded = std::round(static_cast<double>(rate) * 100.0) / 100.0;
        QString text = QString::number(rounded, 'f', 2);
        while (text.endsWith(QLatin1Char('0'))) text.chop(1);
        if (text.endsWith(QLatin1Char('.'))) text.chop(1);
        return text + QStringLiteral("×");
    }
    return QStringLiteral("1×");
}

float PlayerController::resolveRestoredPlaybackRate(float value)
{
    if (!std::isfinite(value)) return 1.0f;
    const QList<float>& rates = availableRates();
    for (const float rate : rates) {
        if (rate == value) return value;
    }
    float best = rates.first();
    double bestDistance = std::abs(static_cast<double>(best) - value);
    for (const float rate : rates) {
        const double distance = std::abs(static_cast<double>(rate) - value);
        if (distance < bestDistance) {
            bestDistance = distance;
            best = rate;
        }
    }
    return best;
}

PlayerController::PlayerController()
{
    // 默认接入网易云；
    // AppState 构造时会用注入的 provider 覆盖。
    m_provider = &NeteaseProvider::shared();
    m_recentlyPlayed = PersistenceStore::shared().loadRecentSongs();
    m_songQualityOverrides = loadSongQualityOverrides();
    AppSettings settings;
    const QJsonValue rawSettings =
        PersistenceStore::shared().loadSetting(QStringLiteral("appSettings"));
    if (rawSettings.isObject()) settings = AppSettings::fromJson(rawSettings.toObject());
    loadPersistedState(settings.resumePlaybackOnLaunch);
    setPreferredQuality(settings.preferredQuality);
    setRequestedQualityValue(songQualityPolicy::effectiveGlobalLevel(m_preferredQuality, m_isAccountVIP));
    if (!QNetworkInformation::instance()) QNetworkInformation::loadDefaultBackend();
    if (auto* network = QNetworkInformation::instance()) {
        const auto update = [this](QNetworkInformation::Reachability reachability) {
            networkChanged(reachability != QNetworkInformation::Reachability::Disconnected);
        };
        update(network->reachability());
        QObject::connect(network, &QNetworkInformation::reachabilityChanged, network, update);
    }
}

// MARK: - 播放控制

void PlayerController::playSongs(const QList<Song>& songs, int startAt)
{
    if (songs.isEmpty()) {
        clearQueue();
        return;
    }
    m_queue.replace(songs, startAt);
    notifyQueueChanged();
    playCurrent();
}

void PlayerController::playCurrent()
{
    QueueItem* item = m_queue.currentItem();
    if (item == nullptr) return;
    playSong(item->song);
}

void PlayerController::playSong(const Song& song)
{
    resetRecovery();
    recordHistory(song);
    beginPlay(song, std::nullopt, true);
}

void PlayerController::recordHistory(const Song& song)
{
    QList<Song> history;
    history.reserve(m_recentlyPlayed.size() + 1);
    for (const Song& existing : std::as_const(m_recentlyPlayed)) {
        if (existing.id != song.id) history.append(existing);
    }
    history.prepend(song);
    while (history.size() > 100) history.removeLast();
    m_recentlyPlayed = history;
    PersistenceWriter::shared().scheduleRecent(history);
    if (onRecentlyPlayedChanged) onRecentlyPlayedChanged();
}

void PlayerController::beginPlay(const Song& song, const std::optional<double>& restoreTime, bool autoplay,
    bool refreshURL)
{
    m_generation += 1;
    const quint64 generation = m_generation;
    cancelPlaybackWork();
    if (m_loadCts) m_loadCts->cancel();
    m_loadCts = std::make_shared<CancellationTokenSource>();
    const CancellationToken ct = m_loadCts->token();
    m_isUserSeeking = false;
    m_isPreview = false;
    setActualQuality(std::nullopt);
    setIsCurrentFromCache(false);
    detachCurrentMedia();
    m_sourceURL.clear();
    m_cacheCandidate.reset();
    m_bufferReady = false;
    m_sourceQualityHint.reset();
    AudioCacheManager::shared().setCurrentCachedSong(std::nullopt);

    setPlaybackState(autoplay ? makeState(PlaybackState::Kind::Loading, song.id)
                              : makeState(PlaybackState::Kind::Paused, song.id));
    setCurrentSong(song);
    setDuration(song.duration);
    m_lastPlaybackPosition = restoreTime.value_or(0);
    setCurrentTime(m_lastPlaybackPosition);
    setBufferedTime(0);
    m_pendingRestoreTime = restoreTime;
    m_pendingAutoplay = autoplay;
    m_pendingUrl.reset();
    persistState();
    m_isLoadInFlight = true;
    m_pendingLoadTask.emplace(loadAndPlay(song, generation, refreshURL, ct));
    m_pendingLoadTask->start();
}

Task<void> PlayerController::loadAndPlay(Song song, quint64 generation, bool refreshURL, CancellationToken ct)
{
    try {
        const PlayableURL playable = co_await resolvePlayable(song, refreshURL, ct);
        onPlayableResolved(playable, song, generation, ct);
    } catch (const MusicException& error) {
        onPlayableFailed(error, song, generation, ct);
    } catch (const std::exception& error) {
        onPlayableFailed(MusicException::unknown(QString::fromUtf8(error.what())), song, generation, ct);
    }
}

Task<PlayableURL> PlayerController::resolvePlayable(const Song& song, bool refreshURL, CancellationToken ct)
{
    if (song.source == SongSource::Local) {
        if (!song.localFileURL || song.localFileURL->isEmpty()) throw MusicException::fileNotFound();
        const QUrl localUrl = toUrl(*song.localFileURL);
        if (!QFileInfo::exists(localUrl.toLocalFile())) throw MusicException::fileNotFound();
        PlayableURL playable;
        playable.url = localUrl.toString();
        AudioQuality quality;
        quality.level = QualityLevel::Unknown;
        quality.isActual = true;
        playable.quality = quality;
        co_return playable;
    }

    const std::optional<QualityLevel> overridden = qualityOverrideFor(song.id);
    const QualityLevel level = songQualityPolicy::effectiveLevel(overridden, m_requestedQuality);
    if (!m_bypassCache && songQualityPolicy::useLocalCache(overridden.has_value())) {
        if (auto cached = AudioCacheManager::shared().cachedItem(song.id)) {
            PlayableURL playable;
            playable.url = cached->url.toString();
            AudioQuality quality;
            quality.level = QualityLevel::Unknown;
            if (cached->bitrateKbps > 0) quality.bitrate = cached->bitrateKbps;
            quality.isActual = true;
            playable.quality = quality;
            playable.isCached = true;
            co_return playable;
        }
    }

    if (!m_networkOnline)
        throw MusicException(m_bypassCache ? MusicErrorKind::DamagedAudioCache : MusicErrorKind::NetworkUnavailable);
    if (m_provider == nullptr) throw MusicException::unknown(QStringLiteral("未设置音乐提供者"));
    PlayableURL remote = co_await m_provider->fetchPlayableURL(song.id, level, refreshURL, ct);
    if (!remote.quality.bitrate) {
        remote.quality.bitrate = songQualityPolicy::derivedBitrateKbps(remote.sizeBytes, song.duration);
    }
    co_return remote;
}

void PlayerController::onPlayableResolved(
    const PlayableURL& playable, const Song& song, quint64 generation, CancellationToken ct)
{
    if (generation != m_generation || ct.isCancellationRequested()) return;
    if (m_playbackState.songId != song.id) return;
    m_isLoadInFlight = false;
    m_sourceURL = toUrl(playable.url);
    m_isPreview = playable.isPreview;
    m_sourceQualityHint = playable.quality;
    setActualQuality(playable.quality);
    setIsCurrentFromCache(playable.isCached);
    if (playable.isCached) AudioCacheManager::shared().setCurrentCachedSong(song.id);
    if (!m_sourceURL.isLocalFile() && song.source == SongSource::Netease
        && songQualityPolicy::shouldWriteCache(qualityOverrideFor(song.id).has_value(), playable.isPreview)) {
        m_cacheCandidate = m_sourceURL;
    }
    CTLog::playback().info(QStringLiteral("播放源: %1 id=%2 质量=%3")
                               .arg(playable.isCached ? QStringLiteral("缓存") : QStringLiteral("在线"), song.id,
                                   quality::displayName(playable.quality.level)));
    if (m_pendingAutoplay) {
        startPlayback(toUrl(playable.url), song, generation);
    } else {
        m_pendingUrl = toUrl(playable.url);
    }
}

void PlayerController::onPlayableFailed(
    const MusicException& error, const Song& song, quint64 generation, CancellationToken ct)
{
    if (generation == m_generation) m_isLoadInFlight = false;
    if (generation != m_generation || ct.isCancellationRequested()) return;
    handlePlayError(error, song);
}

// resume 可能传入 *m_pendingUrl，重置前须持有一份独立的 URL。
void PlayerController::startPlayback(QUrl url, const Song& song, quint64 generation)
{
    detachCurrentMedia();
    m_pendingUrl.reset();
    if (playbackStartOverride) {
        m_hasActiveMedia = true;
        startStallWatch();
        setPlaybackState(makeState(PlaybackState::Kind::Loading, song.id));
        playbackStartOverride(url);
        return;
    }
    try {
        ensureEngine();
    } catch (const MusicException& error) {
        handlePlayError(MusicException::unknown(error.message()), song);
        return;
    }
    setPlaybackState(makeState(PlaybackState::Kind::Loading, song.id));

    const QString songId = song.id;
    AudioEngineCallbacks callbacks;
    callbacks.onPlaying = [this, generation, songId] { onEnginePlaying(generation, songId); };
    callbacks.onPaused = [this, generation, songId] { onEnginePaused(generation, songId); };
    callbacks.onEndReached = [this, generation, songId] { onEngineEndReached(generation, songId); };
    callbacks.onError = [this, generation, songId](const MusicException& error) {
        onEngineError(generation, songId, error);
    };
    callbacks.onAudioFormat = [this, generation](const AudioTrackFormat& format) {
        if (generation != m_generation || m_recoveryError || !m_sourceQualityHint) return;
        auto quality = m_actualQuality.value_or(*m_sourceQualityHint);
        const bool hasMpegLayerHint = quality.codec == QStringLiteral("MP3") || quality.codec == QStringLiteral("MP2");
        if (format.codec && !format.codec->trimmed().isEmpty()
            && (!hasMpegLayerHint || format.codec != QStringLiteral("MPEG Audio"))) quality.codec = format.codec;
        if (format.bitrateKbps.value_or(0) > 0) quality.bitrate = format.bitrateKbps;
        if (format.sampleRate.value_or(0) > 0) quality.sampleRate = format.sampleRate;
        setActualQuality(std::move(quality));
    };
    callbacks.onTimeChanged = [this, generation](double seconds) { onEngineTimeChanged(generation, seconds); };
    callbacks.onDurationChanged = [this, generation](double seconds) {
        onEngineLengthChanged(generation, seconds);
    };
    callbacks.onBuffering = [this, generation, songId](float cache) {
        onEngineBuffering(generation, songId, cache);
    };

    try {
        m_engine->setMediaSource(url, std::move(callbacks));
    } catch (const MusicException& error) {
        handlePlayError(MusicException::unknown(error.message()), song);
        return;
    }
    if (generation != m_generation || m_recoveryError || !m_pendingAutoplay) return;
    m_hasActiveMedia = true;
    applyVolumeToPlayer();
    startStallWatch();
    m_engine->play();
    if (generation == m_generation && m_hasActiveMedia) m_engine->setRate(m_playbackRate);
}

void PlayerController::ensureEngine()
{
    if (m_engineStarted) return;
    if (!m_engine) m_engine = createDefaultAudioEngine();
    if (!m_engine) throw MusicException::unknown(QStringLiteral("无法初始化音频引擎"));
    m_engineStarted = true;
}

void PlayerController::detachCurrentMedia()
{
    if (m_engine && m_engineStarted) {
        try {
            m_engine->stop();
        } catch (...) {
        }
    }
    m_hasActiveMedia = false;
}

void PlayerController::teardownPlayer()
{
    detachCurrentMedia();
    m_engineStarted = false;
}

void PlayerController::applyVolumeToPlayer()
{
    if (!m_engine || !m_engineStarted) return;
    const PlaybackVolumePolicy::Output output = PlaybackVolumePolicy::resolve(m_volume, m_isMuted);
    m_engine->setVolume(output.volume);
    m_engine->setMuted(output.isMuted);
}

void PlayerController::setVolume(float value)
{
    if (m_volume == value) return;
    m_volume = value;
    applyVolumeToPlayer();
    if (onVolumeChanged) onVolumeChanged();
}

void PlayerController::setMuted(bool value)
{
    if (m_isMuted == value) return;
    m_isMuted = value;
    applyVolumeToPlayer();
    if (onVolumeChanged) onVolumeChanged();
}

void PlayerController::setEngine(std::unique_ptr<AudioEngine> engine)
{
    m_engine = std::move(engine);
    m_engineStarted = false;
    m_hasActiveMedia = false;
}

// MARK: - 引擎事件

void PlayerController::onEnginePlaying(quint64 generation, const QString& songId)
{
    if (generation != m_generation) return;
    if (m_playbackState.songId != songId || m_recoveryError || !m_hasActiveMedia) return;
    if (!m_pendingAutoplay) {
        if (m_engine && m_engineStarted) m_engine->pause();
        return;
    }

    if (m_engine && m_engineStarted) {
        const double actual = m_engine->duration();
        if (std::isfinite(actual) && actual > 1 && std::abs(actual - m_duration) > 0.5) {
            CTLog::playback().info(QStringLiteral("时长校正: %1s → %2s")
                                       .arg(m_duration, 0, 'f', 0)
                                       .arg(actual, 0, 'f', 0));
            setDuration(actual);
        }
    }

    if (m_pendingRestoreTime && *m_pendingRestoreTime > 0) {
        const double target = m_duration > 0 ? std::min(*m_pendingRestoreTime, std::max(m_duration - 0.1, 0.0))
                                             : *m_pendingRestoreTime;
        m_isUserSeeking = true;
        if (m_engine) m_engine->setPosition(target);
        m_isUserSeeking = false;
        m_lastPlaybackPosition = target;
        setCurrentTime(target);
        if (timeUpdated) timeUpdated(target);
    }
    m_pendingRestoreTime.reset();

    setPlaybackState(m_pendingAutoplay ? makeState(PlaybackState::Kind::Playing, songId)
                                       : makeState(PlaybackState::Kind::Paused, songId));
    updateNowPlayingInfo();
}

void PlayerController::onEnginePaused(quint64 generation, const QString& songId)
{
    if (generation != m_generation) return;
    if (m_playbackState.songId != songId) return;
    if (m_playbackState.kind == PlaybackState::Kind::Failed) return;
    if (m_pendingAutoplay) return;
    setPlaybackState(makeState(PlaybackState::Kind::Paused, songId));
}

void PlayerController::onEngineEndReached(quint64 generation, const QString& songId)
{
    if (generation != m_generation) return;
    if (m_playbackState.songId != songId || !m_pendingAutoplay || m_recoveryError || !m_hasActiveMedia) return;
    setPlaybackState(makeState(PlaybackState::Kind::Ended, songId));
    handleTrackEnded();
}

void PlayerController::onEngineError(quint64 generation, const QString& songId, const MusicException& error)
{
    if (generation != m_generation || !m_currentSong || m_currentSong->id != songId || m_recoveryError) return;
    if (m_isCurrentFromCache && (error.kind() == MusicErrorKind::DamagedAudioCache
            || (error.kind() == MusicErrorKind::Unknown && AudioCacheManager::hasInvalidHeader(m_sourceURL)))) {
        handlePlayError(MusicException(MusicErrorKind::DamagedAudioCache), *m_currentSong);
    } else if (!m_sourceURL.isLocalFile() && !m_sourceURL.isEmpty() && error.kind() == MusicErrorKind::Unknown) {
        handlePlayError(MusicException(MusicErrorKind::PlaybackStalled), *m_currentSong);
    } else if (!m_isCurrentFromCache && error.kind() == MusicErrorKind::DamagedAudioCache) {
        handlePlayError(MusicException::unsupportedFormat(QStringLiteral("无法解码")), *m_currentSong);
    } else {
        handlePlayError(error, *m_currentSong);
    }
}

void PlayerController::onEngineTimeChanged(quint64 generation, double seconds)
{
    if (generation != m_generation || m_isUserSeeking || !m_currentSong || m_recoveryError
        || !m_pendingAutoplay || !m_hasActiveMedia || m_pendingRestoreTime || !std::isfinite(seconds)
        || seconds < 0) return;
    const bool advanced = seconds > m_lastPlaybackPosition + 0.01;
    if (advanced && m_playbackState.isPlaying()) cancelStallWatch();
    m_lastPlaybackPosition = seconds;
    setCurrentTime(seconds);
    if (timeUpdated) timeUpdated(seconds);
    persistProgressThrottled();

    if (!advanced || !m_bufferReady || !m_networkOnline || !m_cacheCandidate || m_attemptedCache
        || !m_playbackState.isPlaying() || generation != m_generation) return;
    if (!m_cachePlaybackStart) m_cachePlaybackStart = seconds;
    if (seconds - *m_cachePlaybackStart < 6) return;
    m_cacheJob = AudioCacheManager::shared().cacheInBackground(m_currentSong->id, *m_cacheCandidate, m_duration);
    m_cacheCandidate.reset();
    m_attemptedCache = !m_cacheJob.isNull();
}

void PlayerController::onEngineLengthChanged(quint64 generation, double seconds)
{
    if (generation != m_generation) return;
    if (m_playbackState.songId.isEmpty()) return;
    if (!std::isfinite(seconds) || seconds <= 1) return;
    if (std::abs(seconds - m_duration) > 0.5) setDuration(seconds);
}

void PlayerController::onEngineBuffering(quint64 generation, const QString& songId, float cache)
{
    if (generation != m_generation || m_playbackState.songId != songId || m_recoveryError
        || !m_pendingAutoplay) return;
    m_bufferReady = cache >= 100;
    if (!m_bufferReady) {
        cancelCacheDownload();
        setPlaybackState(makeState(PlaybackState::Kind::Buffering, songId));
        startStallWatch();
    } else if (m_playbackState.isBuffering()) {
        setPlaybackState(makeState(PlaybackState::Kind::Playing, songId));
    }
}

void PlayerController::raisePlayingForTesting()
{
    if (!m_currentSong) return;
    onEnginePlaying(m_generation, m_currentSong->id);
}

void PlayerController::raiseTimeChangedForTesting(double seconds)
{
    onEngineTimeChanged(m_generation, seconds);
}

void PlayerController::raiseEndReachedForTesting()
{
    if (!m_currentSong) return;
    onEngineEndReached(m_generation, m_currentSong->id);
}

void PlayerController::raiseErrorForTesting()
{
    if (!m_currentSong) return;
    onEngineError(m_generation, m_currentSong->id, MusicException::unknown(QStringLiteral("播放中断")));
}

void PlayerController::raiseBufferingForTesting(float cache)
{
    if (!m_currentSong) return;
    onEngineBuffering(m_generation, m_currentSong->id, cache);
}

// MARK: - 播放控制（续）

void PlayerController::pause()
{
    m_pendingAutoplay = false;
    cancelPlaybackWork();
    if (m_engine && m_engineStarted) m_engine->pause();
    if (m_playbackState.kind == PlaybackState::Kind::Failed) {
        updateNowPlayingPlaybackState();
        return;
    }
    if (!m_playbackState.songId.isEmpty()) {
        setPlaybackState(makeState(PlaybackState::Kind::Paused, m_playbackState.songId));
    }
    if (m_currentSong) persistState();
    updateNowPlayingPlaybackState();
}

void PlayerController::resume()
{
    if (m_playbackState.kind == PlaybackState::Kind::Failed) {
        retryAfterFailure();
        return;
    }
    if (isPreparingPlayback()) {
        m_pendingAutoplay = true;
        if (!m_playbackState.songId.isEmpty()) {
            setPlaybackState(makeState(PlaybackState::Kind::Loading, m_playbackState.songId));
        }
        updateNowPlayingPlaybackState();
        return;
    }
    if (!m_currentSong) {
        if (m_queue.currentItem() != nullptr) {
            playCurrent();
        } else if (!m_queue.items.isEmpty()) {
            m_queue.jumpTo(m_queue.items.first().id);
            notifyQueueChanged(false);
            playCurrent();
        }
        return;
    }
    if (m_pendingUrl) {
        m_pendingAutoplay = true;
        startPlayback(*m_pendingUrl, *m_currentSong, m_generation);
        updateNowPlayingPlaybackState();
        return;
    }
    if (!m_engine || !m_engineStarted || !m_hasActiveMedia) {
        beginRestoredPlayback(true);
        return;
    }
    // 整个队列播完后引擎停在结束态，只能重新加载；用户拖回过的位置要保留
    const bool atEnd = m_duration > 0 && m_currentTime >= std::max(m_duration - 0.5, 0.0);
    if (m_playbackState.kind == PlaybackState::Kind::Idle && !atEnd) {
        resetRecovery();
        beginPlay(*m_currentSong, m_currentTime > 0 ? std::optional<double>(m_currentTime) : std::nullopt, true);
        return;
    }
    if (atEnd) {
        resetRecovery();
        beginPlay(*m_currentSong, std::nullopt, true);
        return;
    }
    m_pendingAutoplay = true;
    m_engine->resume();
    startStallWatch();
    if (!m_playbackState.songId.isEmpty()) {
        setPlaybackState(makeState(PlaybackState::Kind::Playing, m_playbackState.songId));
    }
    updateNowPlayingPlaybackState();
}

bool PlayerController::isPreparingPlayback() const
{
    if (!m_currentSong) return false;
    return m_isLoadInFlight || m_playbackState.isLoading();
}

void PlayerController::beginRestoredPlayback(bool autoplay)
{
    if (!m_currentSong) return;
    if (m_hasActiveMedia) return;
    if (autoplay) recordHistory(*m_currentSong);
    beginPlay(*m_currentSong, m_currentTime > 0 ? std::optional<double>(m_currentTime) : std::nullopt, autoplay);
}

void PlayerController::togglePlayPause()
{
    switch (m_playbackState.kind) {
    case PlaybackState::Kind::Playing:
    case PlaybackState::Kind::Buffering:
        pause();
        break;
    case PlaybackState::Kind::Loading:
        if (m_pendingAutoplay) {
            pause();
        } else {
            resume();
        }
        break;
    case PlaybackState::Kind::Failed:
        retryAfterFailure();
        break;
    default:
        resume();
        break;
    }
}

void PlayerController::retryAfterFailure(bool automatic)
{
    if (!m_currentSong || !m_recoveryError) return;
    m_pendingAutoplay = true;
    if (!automatic) m_recoveryAttempts = 0;
    if (!m_networkOnline && m_currentSong->source == SongSource::Netease && m_recoveryError->isRetryable()) return;
    const bool refreshURL = m_recoveryError->isRetryable() || m_recoveryError->kind() == MusicErrorKind::NoPlayableURL;
    m_recoveryError.reset();
    const auto position = m_lastPlaybackPosition > 0 ? std::optional<double>(m_lastPlaybackPosition) : std::nullopt;
    beginPlay(*m_currentSong, position, true, refreshURL);
}

void PlayerController::next()
{
    QueueItem* item = m_queue.next();
    if (item == nullptr) return;
    notifyQueueChanged(false);
    playSong(item->song);
}

void PlayerController::previous()
{
    // 已播完（Idle）时「回到开头」不会出声，应直接切到前一首
    if (m_hasActiveMedia && m_playbackState.kind != PlaybackState::Kind::Idle && m_currentTime > 3) {
        seek(0);
        return;
    }
    QueueItem* item = m_queue.previous();
    if (item == nullptr) return;
    notifyQueueChanged(false);
    playSong(item->song);
}

void PlayerController::previewSeek(double time)
{
    if (!std::isfinite(time)) return;
    time = qBound(0.0, time, m_duration > 0 ? m_duration : std::numeric_limits<double>::max());
    m_isUserSeeking = true;
    setCurrentTime(time);
    if (timeUpdated) timeUpdated(time);
}

void PlayerController::commitSeek(double time)
{
    if (!std::isfinite(time)) return;
    time = qBound(0.0, time, m_duration > 0 ? m_duration : std::numeric_limits<double>::max());
    cancelCacheDownload();
    cancelStallWatch();
    m_isUserSeeking = true;
    setCurrentTime(time);
    m_lastPlaybackPosition = time; // 出错重试、换音质都从这里接着播
    if (timeUpdated) timeUpdated(time);
    m_seekToken += 1;
    // 换音质、重试或初次加载时，用户最后一次拖动优先于旧的恢复位置。
    if (m_isLoadInFlight || m_pendingUrl || m_pendingRestoreTime || m_playbackState.isLoading()) {
        m_pendingRestoreTime = time;
    }
    if (m_engine && m_engineStarted && m_hasActiveMedia) m_engine->setPosition(time);
    m_isUserSeeking = false;
    startStallWatch();
    updateNowPlayingElapsedTime();
    if (m_currentSong) persistState();
}

void PlayerController::seek(double time)
{
    commitSeek(time);
}

void PlayerController::seekBy(double seconds)
{
    const double upper = m_duration > 0 ? m_duration : std::numeric_limits<double>::max();
    const double target = std::min(std::max(0.0, m_currentTime + seconds), upper);
    commitSeek(target);
}

void PlayerController::setPlayMode(PlayMode mode)
{
    m_queue.mode = mode;
    notifyQueueChanged(false);
    persistState();
}

void PlayerController::cyclePlayMode()
{
    PlayMode next;
    switch (m_queue.mode) {
    case PlayMode::Sequential:
        next = PlayMode::LoopAll;
        break;
    case PlayMode::LoopAll:
        next = PlayMode::LoopOne;
        break;
    case PlayMode::LoopOne:
        next = PlayMode::Shuffle;
        break;
    default:
        next = PlayMode::Sequential;
        break;
    }
    setPlayMode(next);
}

void PlayerController::appendToQueue(const Song& song)
{
    m_queue.append(song);
    notifyQueueChanged();
    persistState();
}

void PlayerController::appendToQueue(const QList<Song>& songs)
{
    if (songs.isEmpty()) return;
    m_queue.appendRange(songs);
    notifyQueueChanged();
    persistState();
}

void PlayerController::insertNext(const Song& song)
{
    m_queue.insertNext(song);
    notifyQueueChanged();
    persistState();
}

void PlayerController::insertNext(const QList<Song>& songs)
{
    if (songs.isEmpty()) return;
    if (m_queue.currentIndex < 0) {
        m_queue.appendRange(songs);
    } else {
        for (int index = songs.size() - 1; index >= 0; --index) {
            m_queue.insertNext(songs[index]);
        }
    }
    notifyQueueChanged();
    persistState();
}

void PlayerController::removeFromQueue(const QUuid& itemID)
{
    const bool wasCurrent = m_currentSong && m_queue.currentItem() && m_queue.currentItem()->id == itemID;
    const bool removedLastCurrent = wasCurrent && m_queue.currentIndex == m_queue.items.size() - 1;
    const bool keepPlaying = m_playbackState.isPlayIntentActive();
    if (!m_queue.remove(itemID)) return;
    notifyQueueChanged();
    if (!wasCurrent) {
        persistState();
    } else if (removedLastCurrent || !m_queue.currentItem()) {
        stopPlayback();
    } else if (keepPlaying) {
        playSong(m_queue.currentItem()->song);
    } else {
        // 整理暂停的队列不应拉流、写入收听记录或突然出声。
        stopPlayback(m_queue.currentItem()->song);
    }
}

void PlayerController::clearQueue()
{
    m_queue.clear();
    notifyQueueChanged();
    stopPlayback();
}

void PlayerController::moveQueueItems(int fromIndex, int toIndex)
{
    m_queue.move(fromIndex, toIndex);
    notifyQueueChanged();
    persistState();
}

void PlayerController::jumpTo(const QUuid& itemID)
{
    if (m_queue.jumpTo(itemID) && m_queue.currentItem() != nullptr) {
        notifyQueueChanged(false);
        playSong(m_queue.currentItem()->song);
    }
}

// MARK: - 音质

void PlayerController::setRequestedQuality(QualityLevel level)
{
    const QualityLevel resolved = songQualityPolicy::effectiveGlobalLevel(level, m_isAccountVIP);
    if (m_preferredQuality == level && m_requestedQuality == resolved) return;
    setPreferredQuality(level);
    setRequestedQualityValue(resolved);
    persistState();
    if (m_currentSong && m_playbackState.songId == m_currentSong->id
        && !qualityOverrideFor(m_currentSong->id)) {
        reloadCurrentSongForQualityChange();
    }
}

void PlayerController::setAccountIsVIP(bool value)
{
    if (value == m_isAccountVIP) return;
    m_isAccountVIP = value;
    if (onQualityChanged) onQualityChanged();
    const QualityLevel resolved = songQualityPolicy::effectiveGlobalLevel(m_preferredQuality, m_isAccountVIP);
    if (resolved == m_requestedQuality) return;
    setRequestedQualityValue(resolved);
    if (m_currentSong && m_playbackState.songId == m_currentSong->id
        && !qualityOverrideFor(m_currentSong->id)) {
        reloadCurrentSongForQualityChange();
    }
}

void PlayerController::setQualityOverride(std::optional<QualityLevel> level, const QString& songID)
{
    const std::optional<QualityLevel> normalized =
        (level && *level == QualityLevel::Unknown) ? std::nullopt : level;
    if (normalized == qualityOverrideFor(songID)) return;
    if (normalized) {
        m_songQualityOverrides.removeIf(
            [&songID](const SongQualityOverride& entry) { return entry.songID == songID; });
        SongQualityOverride entry;
        entry.songID = songID;
        entry.level = *normalized;
        entry.updatedAt = QDateTime::currentDateTime();
        m_songQualityOverrides.prepend(entry);
        while (m_songQualityOverrides.size() > maxSongQualityOverrides) {
            m_songQualityOverrides.removeLast();
        }
    } else {
        m_songQualityOverrides.removeIf(
            [&songID](const SongQualityOverride& entry) { return entry.songID == songID; });
    }
    saveSongQualityOverrides();
    if (onQualityChanged) onQualityChanged();
    if (m_currentSong && m_currentSong->id == songID) {
        reloadCurrentSongForQualityChange();
    }
}

std::optional<QualityLevel> PlayerController::qualityOverrideFor(const QString& songID) const
{
    for (const SongQualityOverride& entry : m_songQualityOverrides) {
        if (entry.songID == songID) return entry.level;
    }
    return std::nullopt;
}

QualityLevel PlayerController::effectiveQualityFor(const QString& songID) const
{
    return songQualityPolicy::effectiveLevel(qualityOverrideFor(songID), m_requestedQuality);
}

void PlayerController::reloadCurrentSongForQualityChange()
{
    if (!m_currentSong || m_playbackState.kind == PlaybackState::Kind::Idle) return;
    // 启动恢复的歌曲处于静止暂停态（尚未开始加载或创建播放引擎）时，
    // 切换音质或恢复 VIP 状态不得提前发起加载或自动播放，必须等用户主动点击播放。
    if (!m_hasActiveMedia && !m_isLoadInFlight && !m_pendingUrl && !m_recoveryError) return;
    const double time = m_lastPlaybackPosition;
    const bool autoplay = m_pendingAutoplay;
    resetRecovery();
    beginPlay(*m_currentSong, time > 0 ? std::optional<double>(time) : std::nullopt, autoplay);
}

QList<SongQualityOverride> PlayerController::loadSongQualityOverrides()
{
    const QJsonValue raw =
        PersistenceStore::shared().loadSetting(QString::fromLatin1(songQualityOverridesKey));
    QList<SongQualityOverride> overrides;
    const QJsonArray array = json::array(raw);
    for (const QJsonValue& value : array) {
        if (!value.isObject()) continue;
        const QJsonObject object = value.toObject();
        SongQualityOverride entry;
        entry.songID = json::optionalIDString(object.value(QStringLiteral("songID"))).value_or(QString());
        if (entry.songID.isEmpty()) continue;
        entry.level = qualityLevelFromJson(object.value(QStringLiteral("level")), QualityLevel::Unknown);
        entry.updatedAt =
            json::parseDateTime(object.value(QStringLiteral("updatedAt"))).value_or(QDateTime::currentDateTime());
        overrides.append(entry);
    }
    return overrides;
}

void PlayerController::saveSongQualityOverrides()
{
    QJsonArray array;
    for (const SongQualityOverride& entry : std::as_const(m_songQualityOverrides)) {
        QJsonObject object;
        object[QStringLiteral("songID")] = entry.songID;
        object[QStringLiteral("level")] = qualityLevelToJson(entry.level);
        object[QStringLiteral("updatedAt")] = json::dateTimeToJson(entry.updatedAt);
        array.append(object);
    }
    PersistenceStore::shared().saveSetting(
        QString::fromLatin1(songQualityOverridesKey), QJsonValue(array));
}

void PlayerController::setPlaybackRate(float rate)
{
    if (!std::isfinite(rate)) return;
    const float clamped = std::min(std::max(rate, 0.25f), 3.0f);
    if (std::abs(clamped - m_playbackRate) < 0.0001f) return;
    setPlaybackRateValue(clamped);
    if (m_engine && m_engineStarted) {
        m_engine->setRate(clamped);
    }
    persistState();
    updateNowPlayingInfo();
}

// MARK: - 睡眠定时器

void PlayerController::setSleepTimer(double minutes)
{
    if (m_sleepTimerCts) {
        m_sleepTimerCts->cancel();
        m_sleepTimerCts.reset();
    }
    if (minutes <= 0) {
        setSleepTimerEndDate(std::nullopt);
        setSleepTimerRemaining(0);
        return;
    }
    const QDateTime end = QDateTime::currentDateTime().addMSecs(static_cast<qint64>(minutes * 60000.0));
    setSleepTimerEndDate(end);
    setSleepTimerRemaining(minutes * 60);
    auto cts = std::make_shared<CancellationTokenSource>();
    m_sleepTimerCts = cts;
    ct::detach(sleepTimerLoop(end, cts->token()));
}

void PlayerController::cancelSleepTimer()
{
    setSleepTimer(0);
}

Task<void> PlayerController::sleepTimerLoop(QDateTime end, CancellationToken ct)
{
    while (!ct.isCancellationRequested()) {
        const double remaining = QDateTime::currentDateTime().msecsTo(end) / 1000.0;
        if (remaining <= 0) break;
        try {
            co_await ct::Delay(1000, ct);
        } catch (const MusicException&) {
            co_return;
        }
        const double value = remaining;
        setSleepTimerRemaining(std::max(0.0, value));
    }
    if (ct.isCancellationRequested()) co_return;
    setSleepTimerEndDate(std::nullopt);
    setSleepTimerRemaining(0);
    pause();
}

// MARK: - 结束 / 失败处理

void PlayerController::handleTrackEnded()
{
    m_pendingAutoplay = false;
    cancelPlaybackWork();
    QueueItem* item = m_queue.handleEnded();
    if (item != nullptr) {
        notifyQueueChanged(false);
        playSong(item->song);
    } else {
        // 最后一次时间回调可能停在结尾前一小段，补到结尾才会判定为「已播完，从头来」
        if (m_duration > 0) {
            setCurrentTime(m_duration);
            if (timeUpdated) timeUpdated(m_duration);
        }
        setPlaybackState(makeState(PlaybackState::Kind::Idle));
        updateNowPlayingPlaybackState();
    }
}

void PlayerController::handlePlayError(const MusicException& error, const Song& song)
{
    if (m_recoveryError || !m_currentSong || m_currentSong->id != song.id) return;
    const QString songID = song.id;
    const bool damagedCache = m_isCurrentFromCache && error.kind() == MusicErrorKind::DamagedAudioCache;
    const QUrl failedURL = m_sourceURL;
    if (!error.isCancelled()) m_recoveryError = error;
    else m_pendingAutoplay = false;
    cancelPlaybackWork();
    detachCurrentMedia();
    m_sourceURL.clear();
    m_pendingUrl.reset();
    AudioCacheManager::shared().setCurrentCachedSong(std::nullopt);
    if (damagedCache) {
        AudioCacheManager::shared().invalidateDamagedItem(songID, failedURL);
        m_bypassCache = true;
    }
    m_isPreview = false;
    setActualQuality(std::nullopt);
    setIsCurrentFromCache(false);
    setCurrentTime(m_lastPlaybackPosition);
    if (timeUpdated) timeUpdated(m_currentTime);
    if (error.isCancelled()) {
        setPlaybackState(makeState(PlaybackState::Kind::Paused, songID));
    } else {
        const QString reason = error.userFacingMessage();
        setPlaybackState(makeState(PlaybackState::Kind::Failed, songID, reason));
        if (onError) onError(songID, reason);
        scheduleRecovery();
    }
    updateNowPlayingPlaybackState();
    persistState();
}

void PlayerController::networkChanged(bool online)
{
    m_networkOnline = online;
    if (online) scheduleRecovery();
    else {
        if (auto retry = std::exchange(m_retryCts, {})) retry->cancel();
        cancelCacheDownload();
    }
}

void PlayerController::scheduleRecovery()
{
    if (!m_pendingAutoplay || !m_networkOnline || m_retryCts || !m_recoveryError
        || !m_recoveryError->isRetryable() || m_recoveryAttempts >= maxRecoveryAttempts) return;
    const bool limited = m_recoveryError->kind() == MusicErrorKind::RateLimited
        || (m_recoveryError->kind() == MusicErrorKind::ApiError && m_recoveryError->code() == 429);
    const int delay = limited ? 10000 * (m_recoveryAttempts + 1) : 1000 << m_recoveryAttempts;
    m_retryCts = std::make_shared<CancellationTokenSource>();
    ct::detach(recoverAfterDelay(m_generation, delay, m_retryCts->token()));
}

Task<void> PlayerController::playbackDelay(int milliseconds, CancellationToken ct)
{
    if (playbackDelayOverride) co_await playbackDelayOverride(milliseconds, ct);
    else co_await ct::Delay(milliseconds, ct);
}

Task<void> PlayerController::recoverAfterDelay(quint64 generation, int delayMs, CancellationToken ct)
{
    try {
        co_await playbackDelay(delayMs, ct);
    } catch (const MusicException&) {
        co_return;
    }
    if (ct.isCancellationRequested() || generation != m_generation || !m_pendingAutoplay || !m_networkOnline)
        co_return;
    ++m_recoveryAttempts;
    retryAfterFailure(true);
}

void PlayerController::startStallWatch()
{
    if (!m_pendingAutoplay || !m_hasActiveMedia || m_recoveryError || m_stallCts
        || m_sourceURL.isEmpty() || m_sourceURL.isLocalFile()) return;
    m_stallCts = std::make_shared<CancellationTokenSource>();
    ct::detach(checkStallAfterDelay(m_generation, m_lastPlaybackPosition, m_stallCts->token()));
}

Task<void> PlayerController::checkStallAfterDelay(quint64 generation, double initialPosition, CancellationToken ct)
{
    try {
        co_await playbackDelay(15000, ct);
    } catch (const MusicException&) {
        co_return;
    }
    if (ct.isCancellationRequested() || generation != m_generation || !m_pendingAutoplay
        || !m_hasActiveMedia || !m_currentSong || m_recoveryError) co_return;
    m_stallCts.reset();
    if (m_lastPlaybackPosition > initialPosition + 0.05) {
        if (m_playbackState.isBuffering()) startStallWatch();
        co_return;
    }
    handlePlayError(MusicException(m_networkOnline ? MusicErrorKind::PlaybackStalled : MusicErrorKind::NetworkUnavailable),
        *m_currentSong);
}

void PlayerController::cancelStallWatch()
{
    if (auto stall = std::exchange(m_stallCts, {})) stall->cancel();
}

void PlayerController::cancelCacheDownload()
{
    if (!m_cacheJob.isNull()) AudioCacheManager::shared().cancelCacheJob(std::exchange(m_cacheJob, {}));
    m_cachePlaybackStart.reset();
}

void PlayerController::cancelPlaybackWork()
{
    if (auto retry = std::exchange(m_retryCts, {})) retry->cancel();
    cancelStallWatch();
    cancelCacheDownload();
}

void PlayerController::resetRecovery()
{
    m_recoveryError.reset();
    m_recoveryAttempts = 0;
    m_attemptedCache = false;
    m_bypassCache = false;
}

// MARK: - 持久化

PersistedQueue PlayerController::makeSnapshot() const
{
    const PlaybackVolumePolicy::Output output = PlaybackVolumePolicy::resolve(m_volume, m_isMuted);
    return PersistedQueue::from(
        m_queue, m_currentTime, output.volume, output.isMuted, m_requestedQuality, m_playbackRate);
}

void PlayerController::persistState()
{
    m_lastProgressSaveAt = QDateTime::currentDateTime();
    PersistenceWriter::shared().schedule(makeSnapshot());
}

void PlayerController::persistProgressThrottled()
{
    if (m_lastProgressSaveAt.isValid()
        && m_lastProgressSaveAt.msecsTo(QDateTime::currentDateTime()) < progressSaveIntervalMs) {
        return;
    }
    persistState();
}

void PlayerController::persistNow()
{
    PersistenceWriter::shared().persistAndFlush(makeSnapshot(), m_recentlyPlayed);
}

bool PlayerController::loadPersistedState(bool restorePosition)
{
    const auto data = PersistenceStore::shared().loadQueue();
    if (!data) return false;
    m_queue = data->toPlayQueue();
    const PlaybackVolumePolicy::Output output = PlaybackVolumePolicy::resolve(data->volume, data->isMuted);
    setVolume(output.volume);
    setMuted(output.isMuted);
    setRequestedQualityValue(data->requestedQuality);
    setPlaybackRateValue(resolveRestoredPlaybackRate(data->playbackRate));
    setCurrentSong(m_queue.currentItem() != nullptr ? std::optional<Song>(m_queue.currentItem()->song)
                                                   : std::nullopt);
    setDuration(m_currentSong ? m_currentSong->duration : 0);
    m_lastPlaybackPosition = data->restoredPosition(restorePosition);
    setCurrentTime(m_lastPlaybackPosition);
    if (m_currentSong) {
        setPlaybackState(makeState(PlaybackState::Kind::Paused, m_currentSong->id));
    }
    notifyQueueChanged();
    return m_currentSong.has_value();
}

void PlayerController::stopPlayback(std::optional<Song> pausedSong)
{
    m_generation += 1;
    cancelPlaybackWork();
    if (m_loadCts) {
        m_loadCts->cancel();
        m_loadCts.reset();
    }
    m_pendingLoadTask.reset();
    m_isLoadInFlight = false;
    m_isUserSeeking = false;
    teardownPlayer();
    setCurrentSong(std::move(pausedSong));
    setDuration(m_currentSong ? m_currentSong->duration : 0);
    setCurrentTime(0);
    setBufferedTime(0);
    m_pendingRestoreTime.reset();
    m_pendingUrl.reset();
    m_isPreview = false;
    setActualQuality(std::nullopt);
    setIsCurrentFromCache(false);
    AudioCacheManager::shared().setCurrentCachedSong(std::nullopt);
    resetRecovery();
    m_pendingAutoplay = false;
    m_lastPlaybackPosition = 0;
    m_sourceURL.clear();
    m_sourceQualityHint.reset();
    m_cacheCandidate.reset();
    setPlaybackState(m_currentSong ? makeState(PlaybackState::Kind::Paused, m_currentSong->id)
                                   : makeState(PlaybackState::Kind::Idle));
    updateNowPlayingPlaybackState();
    persistState();
}

void PlayerController::notifyQueueChanged(bool entriesChanged)
{
    if (entriesChanged) ++m_queueEntriesRevision;
    if (onQueueChanged) onQueueChanged();
}

void PlayerController::updateNowPlayingInfo() {}

void PlayerController::updateNowPlayingElapsedTime() {}

void PlayerController::updateNowPlayingPlaybackState() {}

// MARK: - 状态写入

void PlayerController::setPlaybackState(PlaybackState state)
{
    if (m_playbackState.kind == state.kind && m_playbackState.songId == state.songId
        && m_playbackState.reason == state.reason) {
        return;
    }
    m_playbackState = std::move(state);
    if (onStateChanged) onStateChanged();
}

void PlayerController::setCurrentSong(std::optional<Song> song)
{
    if (m_currentSong == song) return;
    m_currentSong = std::move(song);
    if (onSongChanged) onSongChanged();
}

void PlayerController::setDuration(double value)
{
    if (m_duration == value) return;
    m_duration = value;
    if (onDurationChanged) onDurationChanged();
}

void PlayerController::setCurrentTime(double value)
{
    if (m_currentTime == value) return;
    m_currentTime = value;
    if (onPositionChanged) onPositionChanged();
}

void PlayerController::setBufferedTime(double value)
{
    if (m_bufferedTime == value) return;
    m_bufferedTime = value;
    if (onPositionChanged) onPositionChanged();
}

void PlayerController::setPreferredQuality(QualityLevel value)
{
    if (m_preferredQuality == value) return;
    m_preferredQuality = value;
    if (onQualityChanged) onQualityChanged();
}

void PlayerController::setRequestedQualityValue(QualityLevel value)
{
    if (m_requestedQuality == value) return;
    m_requestedQuality = value;
    if (onQualityChanged) onQualityChanged();
}

void PlayerController::setActualQuality(std::optional<AudioQuality> value)
{
    if (m_actualQuality == value) return;
    m_actualQuality = std::move(value);
    if (onQualityChanged) onQualityChanged();
}

void PlayerController::setIsCurrentFromCache(bool value)
{
    if (m_isCurrentFromCache == value) return;
    m_isCurrentFromCache = value;
    if (onQualityChanged) onQualityChanged();
}

void PlayerController::setPlaybackRateValue(float value)
{
    if (m_playbackRate == value) return;
    m_playbackRate = value;
    if (onPlaybackRateChanged) onPlaybackRateChanged();
}

void PlayerController::setSleepTimerEndDate(std::optional<QDateTime> value)
{
    if (m_sleepTimerEndDate == value) return;
    m_sleepTimerEndDate = std::move(value);
    if (onSleepTimerChanged) onSleepTimerChanged();
}

void PlayerController::setSleepTimerRemaining(double value)
{
    if (m_sleepTimerRemaining == value) return;
    m_sleepTimerRemaining = value;
    if (onSleepTimerChanged) onSleepTimerChanged();
}

// MARK: - 只读派生

std::optional<PlayingSourceInfo> PlayerController::playingSource() const
{
    if (!m_currentSong) return std::nullopt;
    const auto meta = AudioCacheManager::shared().meta(m_currentSong->id);
    return playingSourceFormatter::describe(m_actualQuality, m_currentSong->source == SongSource::Netease
        ? effectiveQualityFor(m_currentSong->id) : QualityLevel::Unknown, m_isCurrentFromCache,
        meta ? std::optional<QString>(meta->formatName) : std::nullopt,
        meta ? std::optional<int>(meta->bitrateKbps) : std::nullopt,
        AudioCacheManager::shared().cachingSongIDs().contains(m_currentSong->id), m_isPreview);
}

bool PlayerController::isRateAdjusted() const
{
    return std::abs(m_playbackRate - 1.0f) > 0.01f;
}

QString PlayerController::playbackRateLabel() const
{
    return isRateAdjusted() ? rateLabel(m_playbackRate) : QString();
}

bool PlayerController::currentSongUsesOverride() const
{
    return m_currentSong && qualityOverrideFor(m_currentSong->id).has_value();
}

} // namespace ct
