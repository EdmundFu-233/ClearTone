#include <QtTest>

#include "Playback/AudioCacheManager.h"
#include "Playback/PlayerController.h"
#include "Providers/Netease/NeteaseProvider.h"
#include "TestSupport.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QScopeGuard>

using namespace ct;
using namespace ct::tests;

namespace {

Song song(const QString& id)
{
    Song result;
    result.id = id;
    result.title = id;
    result.duration = 90;
    result.source = SongSource::Netease;
    return result;
}

QUrl fixture(const QString& filename)
{
    return QUrl::fromLocalFile(QFileInfo(QString::fromUtf8(__FILE__)).dir()
        .absoluteFilePath(QStringLiteral("../../Tests/Fixtures/Playback/") + filename));
}

class Provider : public StubMusicProvider {
public:
    using StubMusicProvider::fetchPlayableURL;
    struct Request {
        QString id;
        QualityLevel quality;
        bool refresh;
    };

    QList<Request> requests;
    std::optional<MusicException> failure;
    bool failOnlyFirst = true;
    TestGate* holdFirst = nullptr;
    QUrl firstURL;
    QUrl nextURL = fixture(QStringLiteral("tone-aac.m4a"));

    Task<PlayableURL> fetchPlayableURL(const QString& id, QualityLevel quality, bool refresh,
        CancellationToken) override
    {
        requests.push_back({id, quality, refresh});
        const bool first = requests.size() == 1;
        if (first && holdFirst) co_await *holdFirst;
        if (failure && (!failOnlyFirst || first)) throw *failure;
        PlayableURL playable;
        playable.url = (first && !firstURL.isEmpty() ? firstURL : nextURL).toString();
        playable.quality.level = quality;
        playable.quality.codec = QStringLiteral("FLAC");
        co_return playable;
    }
};

class Clock {
public:
    QList<int> waits;

    Task<void> sleep(int delay, CancellationToken token)
    {
        waits.push_back(delay);
        auto gate = std::make_shared<TestGate>();
        m_pending.append({delay, gate});
        co_await *gate;
        if (token.isCancellationRequested()) throw MusicException::cancelled();
    }

    void release(int delay)
    {
        for (auto it = m_pending.begin(); it != m_pending.end(); ++it) {
            if (it->first != delay) continue;
            const auto gate = it->second;
            m_pending.erase(it);
            gate->open();
            return;
        }
    }

    void releaseAll()
    {
        const auto pending = std::exchange(m_pending, {});
        for (const auto& wait : pending) wait.second->open();
    }

private:
    QList<QPair<int, std::shared_ptr<TestGate>>> m_pending;
};

class Engine : public AudioEngine {
public:
    AudioEngineCallbacks callbacks;
    QList<QUrl> sources;
    double lastSeek = -1;
    int starts = 0;
    void setMediaSource(const QUrl& url, AudioEngineCallbacks value) override
    {
        sources.append(url);
        callbacks = std::move(value);
    }
    void play() override { ++starts; callbacks.onPlaying(); }
    void pause() override {}
    void resume() override { play(); }
    void stop() override {}
    void setPosition(double seconds) override { lastSeek = seconds; }
    void setVolume(float) override {}
    void setMuted(bool) override {}
    void setRate(float) override {}
    double position() const override { return lastSeek; }
    double duration() const override { return 90; }
};

struct Harness {
    PlayerController& player = PlayerController::shared();
    Provider provider;
    Clock clock;
    Engine* engine = nullptr;

    Harness()
    {
        player.clearQueue();
        auto backend = std::make_unique<Engine>();
        engine = backend.get();
        player.setEngine(std::move(backend));
        player.setProvider(&provider);
        player.networkChangedForTesting(true);
        player.playbackDelayOverride = [this](int delay, CancellationToken token) { return clock.sleep(delay, token); };
    }

    ~Harness()
    {
        player.clearQueue();
        player.playbackDelayOverride = nullptr;
        clock.releaseAll();
        QTest::qWait(5);
        player.setProvider(&NeteaseProvider::shared());
        player.setEngine(nullptr);
    }
};

template<typename T>
Task<void> collect(Task<T> task, std::optional<T>& value, std::optional<MusicErrorKind>& error, bool& done)
{
    try {
        value = co_await task;
    } catch (const MusicException& failure) {
        error = failure.kind();
    }
    done = true;
}

struct Fetch {
    std::optional<PlayableURL> value;
    std::optional<MusicErrorKind> error;
    bool done = false;
};

struct Endpoint {
    QString account = QStringLiteral("a");
    QHash<QString, int> calls;
    QList<QUrl> probes;

    Task<QByteArray> response(QHash<QString, QString> query, CancellationToken ct)
    {
        if (ct.isCancellationRequested()) throw MusicException::cancelled();
        const QString id = query.value(QStringLiteral("id"));
        const QString key = account + QLatin1Char('/') + id + QLatin1Char('/') + query.value(QStringLiteral("level"));
        const int count = ++calls[key];
        if (id == QLatin1String("auth")) co_return QByteArray(R"({"code":403})");
        if (id == QLatin1String("denied")) co_return QByteArray(R"({"code":200,"data":[{"code":-110}]})");
        const QUrl url(QStringLiteral("https://example.invalid/%1/%2").arg(key).arg(count));
        QJsonObject track{{QStringLiteral("url"), url.toString()}, {QStringLiteral("type"), QStringLiteral("mp3")}};
        co_return QJsonDocument(QJsonObject{{QStringLiteral("code"), 200},
            {QStringLiteral("data"), QJsonArray{track}}}).toJson(QJsonDocument::Compact);
    }

    Task<int> probe(QUrl url, CancellationToken)
    {
        probes.append(url);
        co_return url.path().contains(QStringLiteral("/expired/lossless/")) && url.fileName() == QLatin1String("1") ? 403 : 206;
    }
};

} // namespace

class PlaybackRecoveryTests : public QObject {
    Q_OBJECT

private slots:
    void timeoutRetriesAndKeepsQueue();
    void waitsOfflineThenRestoresPosition();
    void longStallRefreshesAtLastProgress();
    void stopsAfterThreeAttempts();
    void damagedCacheWaitsOfflineAndFallsBackOnline();
    void pauseBeforeAndAfterError();
    void oldBackoffDoesNotCrossSongClearOrQualityChange();
    void lateURLAndCodecCannotReplaceNewSource();
    void scopedAddressRefreshAndErrors();
    void downloadedM4AIsRetainedForOfflinePlayback();
    void finishedQueueCanGoBackSeekAndReplay();
    void seekUpdatesRetryPosition();
    void seekDuringLoadSurvivesPauseAndResume();
    void removingPausedItemStaysSilentUntilResume();
    void removingPlayingItemAdvancesOnlyOnce();
    void finishedItemQualityOverrideDoesNotReload();
    void realMediaCodec_data();
    void realMediaCodec();
};

void PlaybackRecoveryTests::finishedQueueCanGoBackSeekAndReplay()
{
    Harness h;
    h.provider.failure.reset();
    h.player.playSongs({song(QStringLiteral("a")), song(QStringLiteral("b"))}, 1);
    QTRY_COMPARE(h.engine->starts, 1);
    h.player.raiseTimeChangedForTesting(89);
    h.player.raiseEndReachedForTesting();
    QCOMPARE(h.player.playbackState().kind, PlaybackState::Kind::Idle);

    // 拖回中间再点播放：必须重新加载并从那里接着放
    h.player.commitSeek(30);
    h.player.resume();
    QTRY_COMPARE(h.engine->starts, 2);
    QTRY_VERIFY(h.player.playbackState().isPlaying());
    QCOMPARE(h.engine->lastSeek, 30.0);

    // 播完后按「上一首」应切到前一首，而不是对着结束的歌回到开头
    h.player.raiseTimeChangedForTesting(89);
    h.player.raiseEndReachedForTesting();
    h.player.previous();
    QCOMPARE(h.player.currentSong()->id, QStringLiteral("a"));
    QTRY_VERIFY(h.player.playbackState().isPlaying());
}

void PlaybackRecoveryTests::seekUpdatesRetryPosition()
{
    Harness h;
    h.player.playSongs({song(QStringLiteral("a"))}, 0);
    QTRY_COMPARE(h.engine->starts, 1);
    h.player.raiseTimeChangedForTesting(10);
    h.player.commitSeek(60);
    h.player.raiseErrorForTesting();
    QCOMPARE(h.player.currentTime(), 60.0);
}

void PlaybackRecoveryTests::seekDuringLoadSurvivesPauseAndResume()
{
    Harness h;
    TestGate gate;
    const auto release = qScopeGuard([&] { gate.open(); });
    h.provider.holdFirst = &gate;
    h.provider.firstURL = QUrl(QStringLiteral("https://example.invalid/deferred"));
    h.player.playSongs({song(QStringLiteral("deferred"))});
    QTRY_COMPARE(h.provider.requests.size(), 1);
    h.player.commitSeek(20);
    h.player.pause();
    h.player.commitSeek(37);
    gate.open();
    QTRY_VERIFY(!h.player.isLoadInFlight());
    QCOMPARE(h.engine->starts, 0);
    h.player.resume();
    QTRY_COMPARE(h.engine->starts, 1);
    QCOMPARE(h.engine->sources.back(), h.provider.firstURL);
    QCOMPARE(h.engine->lastSeek, 37.0);
    QCOMPARE(h.provider.requests.size(), 1);
    h.player.commitSeek(-7);
    QCOMPARE(h.engine->lastSeek, 0.0);
    h.player.commitSeek(150);
    QCOMPARE(h.player.currentTime(), 90.0);
    QCOMPARE(h.engine->lastSeek, 90.0);
}

void PlaybackRecoveryTests::removingPausedItemStaysSilentUntilResume()
{
    Harness h;
    h.player.playSongs({song(QStringLiteral("paused")), song(QStringLiteral("up-next"))});
    QTRY_COMPARE(h.engine->starts, 1);
    auto staleEnd = h.engine->callbacks.onEndReached;
    h.player.raiseTimeChangedForTesting(32);
    h.player.pause();
    h.player.removeFromQueue(h.player.queue().currentItem()->id);
    staleEnd();
    QCOMPARE(h.player.currentSong()->id, QStringLiteral("up-next"));
    QCOMPARE(h.player.playbackState().kind, PlaybackState::Kind::Paused);
    QCOMPARE(h.player.currentTime(), 0.0);
    QVERIFY(!h.player.isLoadInFlight());
    QCOMPARE(h.provider.requests.size(), 1);
    QCOMPARE(h.player.recentlyPlayed().first().id, QStringLiteral("paused"));
    h.player.resume();
    QTRY_COMPARE(h.engine->starts, 2);
    QCOMPARE(h.player.recentlyPlayed().first().id, QStringLiteral("up-next"));
}

void PlaybackRecoveryTests::removingPlayingItemAdvancesOnlyOnce()
{
    Harness h;
    h.player.playSongs({song(QStringLiteral("first")), song(QStringLiteral("second"))});
    QTRY_COMPARE(h.engine->starts, 1);
    auto staleEnd = h.engine->callbacks.onEndReached;
    h.player.removeFromQueue(h.player.queue().currentItem()->id);
    QTRY_COMPARE(h.engine->starts, 2);
    staleEnd();
    QCOMPARE(h.player.currentSong()->id, QStringLiteral("second"));
    QVERIFY(h.player.playbackState().isPlaying());
    h.player.removeFromQueue(h.player.queue().currentItem()->id);
    QVERIFY(!h.player.currentSong());
    QCOMPARE(h.player.playbackState().kind, PlaybackState::Kind::Idle);
}

void PlaybackRecoveryTests::finishedItemQualityOverrideDoesNotReload()
{
    Harness h;
    const auto id = QStringLiteral("finished");
    h.player.playSongs({song(id)});
    QTRY_COMPARE(h.engine->starts, 1);
    h.player.raiseEndReachedForTesting();
    h.player.setQualityOverride(QualityLevel::Lossless, id);
    QCOMPARE(h.player.playbackState().kind, PlaybackState::Kind::Idle);
    QCOMPARE(h.provider.requests.size(), 1);
    h.player.setQualityOverride(std::nullopt, id);
    h.player.resume();
    QTRY_COMPARE(h.engine->starts, 2);
    QCOMPARE(h.player.currentTime(), 0.0);
}

void PlaybackRecoveryTests::timeoutRetriesAndKeepsQueue()
{
    Harness h;
    h.provider.failure = MusicException::requestTimeout();
    h.player.playSongs({song(QStringLiteral("a")), song(QStringLiteral("b"))}, 1);
    QTRY_VERIFY(h.clock.waits.contains(1000));
    QCOMPARE(h.provider.requests.size(), 1);
    h.clock.release(1000);
    QTRY_COMPARE(h.engine->starts, 1);
    QCOMPARE(h.player.queue().currentIndex, 1);
    QCOMPARE(h.provider.requests.size(), 2);
    QCOMPARE(h.provider.requests.back().id, QStringLiteral("b"));
    QVERIFY(h.provider.requests.back().refresh);
}

void PlaybackRecoveryTests::waitsOfflineThenRestoresPosition()
{
    Harness h;
    h.provider.firstURL = QUrl(QStringLiteral("https://example.invalid/expired"));
    h.player.playSongs({song(QStringLiteral("first")), song(QStringLiteral("next"))});
    QTRY_COMPARE(h.engine->starts, 1);
    h.engine->callbacks.onTimeChanged(7);
    h.player.networkChangedForTesting(false);
    h.engine->callbacks.onError(MusicException(MusicErrorKind::StreamURLInvalid));
    QCOMPARE(h.player.currentTime(), 7.0);
    QCOMPARE(h.player.queue().currentIndex, 0);
    QVERIFY(!h.clock.waits.contains(1000));
    h.player.networkChangedForTesting(true);
    QTRY_VERIFY(h.clock.waits.contains(1000));
    h.clock.release(1000);
    QTRY_COMPARE(h.engine->starts, 2);
    QCOMPARE(h.engine->lastSeek, 7.0);
    QCOMPARE(h.engine->sources.back(), h.provider.nextURL);
    QCOMPARE(h.player.queue().currentIndex, 0);
}

void PlaybackRecoveryTests::longStallRefreshesAtLastProgress()
{
    Harness h;
    h.provider.firstURL = QUrl(QStringLiteral("https://example.invalid/stalled"));
    h.player.playSongs({song(QStringLiteral("stall")), song(QStringLiteral("next"))});
    QTRY_COMPARE(h.engine->starts, 1);
    QTRY_VERIFY(h.clock.waits.contains(15000));
    h.engine->callbacks.onTimeChanged(11);
    h.clock.release(15000);
    h.engine->callbacks.onBuffering(12);
    QTRY_COMPARE(h.clock.waits.count(15000), 2);
    QCOMPARE(h.provider.requests.size(), 1);
    h.clock.release(15000);
    QTRY_VERIFY(h.clock.waits.contains(1000));
    h.clock.release(1000);
    QTRY_COMPARE(h.engine->starts, 2);
    QCOMPARE(h.engine->lastSeek, 11.0);
    QVERIFY(h.provider.requests.back().refresh);
    QCOMPARE(h.player.queue().currentIndex, 0);
}

void PlaybackRecoveryTests::stopsAfterThreeAttempts()
{
    Harness h;
    h.provider.failOnlyFirst = false;
    h.provider.failure = MusicException::apiError(503, QStringLiteral("temporary"));
    h.player.playSongs({song(QStringLiteral("bounded")), song(QStringLiteral("next"))});
    for (const int delay : {1000, 2000, 4000}) {
        QTRY_VERIFY(h.clock.waits.contains(delay));
        h.clock.release(delay);
    }
    QTRY_COMPARE(h.provider.requests.size(), 4);
    QTRY_COMPARE(h.player.playbackState().kind, PlaybackState::Kind::Failed);
    QCOMPARE(h.clock.waits, (QList<int>{1000, 2000, 4000}));
    QCOMPARE(h.player.queue().currentIndex, 0);
}

void PlaybackRecoveryTests::damagedCacheWaitsOfflineAndFallsBackOnline()
{
    Harness h;
    auto& cache = AudioCacheManager::shared();
    cache.clearAll();
    const auto cleanup = qScopeGuard([&] { h.player.clearQueue(); cache.clearAll(); });
    const QString damaged = QStringLiteral("bad");
    const QString intact = QStringLiteral("good");
    const QUrl fixtureDownload(QStringLiteral("data:audio/mpeg;base64,AAAAAAAAAAAAAAAA"));
    QVERIFY(!cache.cacheInBackground(damaged, fixtureDownload, 0).isNull());
    QVERIFY(!cache.cacheInBackground(intact, fixtureDownload, 0).isNull());
    QTRY_VERIFY(cache.cachedItem(damaged) && cache.cachedItem(intact));

    h.player.networkChangedForTesting(false);
    h.player.playSongs({song(damaged), song(intact)});
    QTRY_COMPARE(h.engine->starts, 1);
    QCOMPARE(h.engine->sources.front(), cache.cachedItem(damaged)->url);
    h.engine->callbacks.onTimeChanged(4);
    h.engine->callbacks.onError(MusicException(MusicErrorKind::DamagedAudioCache));
    QCOMPARE(h.player.playbackState().kind, PlaybackState::Kind::Failed);
    QVERIFY(!cache.cachedItem(damaged));
    QVERIFY(cache.cachedItem(intact));
    QCOMPARE(h.player.currentTime(), 4.0);
    QCOMPARE(h.player.queue().currentIndex, 0);
    QVERIFY(h.provider.requests.isEmpty());

    h.player.networkChangedForTesting(true);
    QTRY_VERIFY(h.clock.waits.contains(1000));
    h.clock.release(1000);
    QTRY_COMPARE(h.engine->starts, 2);
    QCOMPARE(h.engine->sources.back(), h.provider.nextURL);
    QCOMPARE(h.engine->lastSeek, 4.0);
    QCOMPARE(h.player.queue().currentIndex, 0);
}

void PlaybackRecoveryTests::pauseBeforeAndAfterError()
{
    for (bool first : {true, false}) {
        Harness h;
        TestGate gate;
        const auto release = qScopeGuard([&] { gate.open(); });
        h.provider.holdFirst = &gate;
        h.provider.failure = MusicException::requestTimeout();
        h.player.playSongs({song(QStringLiteral("current")), song(QStringLiteral("next"))});
        QTRY_COMPARE(h.provider.requests.size(), 1);
        if (first) h.player.pause();
        gate.open();
        QTRY_COMPARE(h.player.playbackState().kind, PlaybackState::Kind::Failed);
        if (!first) {
            QTRY_VERIFY(h.clock.waits.contains(1000));
            h.player.pause();
        }
        h.clock.releaseAll();
        QTest::qWait(10);
        QCOMPARE(h.provider.requests.size(), 1);
        QCOMPARE(h.engine->starts, 0);
        h.player.resume();
        QTRY_COMPARE(h.engine->starts, 1);
        QCOMPARE(h.provider.requests.size(), 2);
    }
}

void PlaybackRecoveryTests::oldBackoffDoesNotCrossSongClearOrQualityChange()
{
    for (int action : {0, 1, 2}) {
        Harness h;
        h.provider.failure = MusicException::requestTimeout();
        h.player.playSongs({song(QStringLiteral("old")), song(QStringLiteral("new"))});
        QTRY_VERIFY(h.clock.waits.contains(1000));
        if (action == 0) h.player.next();
        else if (action == 1) h.player.clearQueue();
        else h.player.setQualityOverride(QualityLevel::Lossless, QStringLiteral("old"));
        h.clock.release(1000);
        if (action == 1) {
            QTest::qWait(10);
            QCOMPARE(h.provider.requests.size(), 1);
            QVERIFY(!h.player.currentSong());
        } else {
            QTRY_COMPARE(h.engine->starts, 1);
            QCOMPARE(h.provider.requests.size(), 2);
            QVERIFY(!h.provider.requests.back().refresh);
            if (action == 2) {
                QCOMPARE(h.provider.requests.back().quality, QualityLevel::Lossless);
                h.player.clearQueue();
                h.player.setQualityOverride(std::nullopt, QStringLiteral("old"));
            }
        }
    }
}

void PlaybackRecoveryTests::lateURLAndCodecCannotReplaceNewSource()
{
    Harness h;
    TestGate gate;
    const auto release = qScopeGuard([&] { gate.open(); });
    h.provider.holdFirst = &gate;
    h.provider.firstURL = QUrl(QStringLiteral("https://example.invalid/unused"));
    h.player.playSongs({song(QStringLiteral("abandoned")), song(QStringLiteral("middle")), song(QStringLiteral("latest"))});
    QTRY_COMPARE(h.provider.requests.size(), 1);
    h.player.next();
    QTRY_COMPARE(h.engine->starts, 1);
    auto staleFormat = h.engine->callbacks.onAudioFormat;
    h.player.next();
    QTRY_COMPARE(h.engine->starts, 2);
    h.engine->callbacks.onAudioFormat({QStringLiteral("AAC"), 91, 48000});
    h.engine->callbacks.onAudioFormat({std::nullopt, 0, std::nullopt});
    QCOMPARE(h.player.actualQuality()->sampleRate.value_or(0), 48000);
    QCOMPARE(h.player.actualQuality()->bitrate.value_or(0), 91);
    staleFormat({QStringLiteral("ALAC"), 700, 96000});
    gate.open();
    QTest::qWait(20);
    QCOMPARE(h.player.currentSong()->id, QStringLiteral("latest"));
    QCOMPARE(h.player.actualQuality()->codec.value_or(QString()), QStringLiteral("AAC"));
    QCOMPARE(h.player.actualQuality()->sampleRate.value_or(0), 48000);
    QCOMPARE(h.engine->starts, 2);
    QVERIFY(!AudioCacheManager::shared().cachingSongIDs().contains(QStringLiteral("abandoned")));
}

void PlaybackRecoveryTests::scopedAddressRefreshAndErrors()
{
    Endpoint stub;
    NeteaseProvider provider(NeteaseProvider::PlaybackTransport{
        [&] { return std::optional<QString>(stub.account); },
        [&](QHash<QString, QString> query, CancellationToken ct) { return stub.response(query, ct); },
        [&](QUrl url, CancellationToken ct) { return stub.probe(url, ct); }
    });
    auto fetch = [&](const QString& id, QualityLevel quality, bool refresh = false) {
        Fetch result;
        auto task = collect(provider.fetchPlayableURL(id, quality, refresh, CancellationToken::none()),
            result.value, result.error, result.done);
        task.start();
        if (!until([&] { return result.done; })) QTest::qFail("playback request did not complete", __FILE__, __LINE__);
        return result;
    };
    const auto old = fetch(QStringLiteral("expired"), QualityLevel::Lossless);
    QCOMPARE(old.error, std::optional(MusicErrorKind::StreamURLInvalid));
    const auto unrelated = fetch(QStringLiteral("other"), QualityLevel::Lossless);
    const auto quality = fetch(QStringLiteral("expired"), QualityLevel::ExHigh);
    stub.account = QStringLiteral("b");
    const auto otherAccount = fetch(QStringLiteral("other"), QualityLevel::Lossless);
    QCOMPARE(otherAccount.value->url.contains(QStringLiteral("/b/")), true);
    stub.account = QStringLiteral("a");
    const auto fresh = fetch(QStringLiteral("expired"), QualityLevel::Lossless, true);
    QVERIFY(fresh.value->url.endsWith(QStringLiteral("/2")));
    QCOMPARE(fetch(QStringLiteral("other"), QualityLevel::Lossless).value->url, unrelated.value->url);
    QCOMPARE(fetch(QStringLiteral("expired"), QualityLevel::ExHigh).error, quality.error);
    QCOMPARE(stub.calls.value(QStringLiteral("a/other/lossless")), 1);
    QCOMPARE(fetch(QStringLiteral("auth"), QualityLevel::Lossless).error, std::optional(MusicErrorKind::ApiError));
    QCOMPARE(fetch(QStringLiteral("denied"), QualityLevel::Lossless).error,
        std::optional(MusicErrorKind::PlaybackAccessDenied));
}

void PlaybackRecoveryTests::downloadedM4AIsRetainedForOfflinePlayback()
{
    QFile original(fixture(QStringLiteral("tone-aac.m4a")).toLocalFile());
    QVERIFY(original.open(QIODevice::ReadOnly));
    const QByteArray bytes = original.readAll();
    QVERIFY(!bytes.isEmpty());
    QTemporaryDir directory;
    QVERIFY(directory.isValid());
    const QString id = QStringLiteral("m4a-cache");
    {
        AudioCacheManager cache(directory.path());
        const QUrl misleadingURL(QStringLiteral("data:audio/mpeg;base64,")
            + QString::fromLatin1(bytes.toBase64()));
        QVERIFY(!cache.cacheInBackground(id, misleadingURL, 0).isNull());
        QTRY_VERIFY(cache.cachedSongIDs().contains(id));
    }
    AudioCacheManager reopened(directory.path());
    const auto item = reopened.cachedItem(id);
    QVERIFY(item);
    QFile saved(item->url.toLocalFile());
    QCOMPARE(QFileInfo(saved.fileName()).suffix(), QStringLiteral("m4a"));
    QVERIFY(saved.open(QIODevice::ReadOnly));
    QCOMPARE(saved.readAll(), bytes);
    saved.close();
#ifdef CT_HAVE_LIBVLC
    QString codec;
    double position = 0;
    bool ended = false;
    auto engine = createDefaultAudioEngine(false);
    AudioEngineCallbacks callbacks;
    callbacks.onAudioFormat = [&](const AudioTrackFormat& format) { codec = format.codec.value_or(QString()); };
    callbacks.onTimeChanged = [&](double seconds) { position = seconds; };
    callbacks.onEndReached = [&] { ended = true; };
    engine->setMediaSource(item->url, std::move(callbacks));
    engine->setMuted(true);
    engine->play();
    QVERIFY2(until([&] { return !codec.isEmpty() && (position > 0 || ended); }),
        "No audio track metadata or decoding progress from the reopened cache");
    QCOMPARE(codec, QStringLiteral("AAC"));
    engine->stop();
#endif
}

void PlaybackRecoveryTests::realMediaCodec_data()
{
    QTest::addColumn<QString>("filename");
    QTest::addColumn<QString>("codec");
    QTest::newRow("mp3") << QStringLiteral("tone-mp3.mp3") << QStringLiteral("MP3");
    QTest::newRow("flac") << QStringLiteral("tone-flac.flac") << QStringLiteral("FLAC");
    QTest::newRow("aac") << QStringLiteral("tone-aac.m4a") << QStringLiteral("AAC");
#if QT_VERSION >= QT_VERSION_CHECK(6, 12, 0) || defined(CT_HAVE_LIBVLC)
    QTest::newRow("alac") << QStringLiteral("tone-alac.m4a") << QStringLiteral("ALAC");
#endif
}

void PlaybackRecoveryTests::realMediaCodec()
{
#if defined(Q_OS_MACOS) && !defined(CT_HAVE_LIBVLC)
    QSKIP("Use libVLC on macOS for fixture playback; the Darwin Qt plugin needs a system audio output");
#endif
    QFETCH(QString, filename);
    QFETCH(QString, codec);
    auto engine = createDefaultAudioEngine(false);
    QVERIFY(engine);
    QString actual;
    QString error;
    AudioEngineCallbacks callbacks;
    callbacks.onAudioFormat = [&](const AudioTrackFormat& format) { actual = format.codec.value_or(QString()); };
    callbacks.onError = [&](const MusicException& failure) { error = failure.userFacingMessage(); };
    const QUrl url = fixture(filename);
    QVERIFY(QFileInfo::exists(url.toLocalFile()));
    engine->setMediaSource(url, std::move(callbacks));
    engine->setMuted(true);
    engine->play();
    QVERIFY2(until([&] { return !actual.isEmpty() || !error.isEmpty(); }), "No audio track metadata");
    QVERIFY2(error.isEmpty(), qPrintable(error));
    QCOMPARE(actual, codec);
    engine->stop();
}

QTEST_MAIN(PlaybackRecoveryTests)
#include "tst_playback_recovery.moc"
